//! The marks a Host keeps while it measures how long input has stayed
//! refused for memory. A wait that ended another way leaves nothing behind
//! that could end a session early.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const pressure = glowcap.foundation.pressure;
const model = glowcap.ocapn.model;
const openWidgetPair = @import("vow/widget_pair.zig").open;
const sealed_pair = @import("../../support/sealed_pair.zig");

const patience_ms: i64 = driver.core.transport_close_ms;

fn options() Host.Options {
    var set = Host.Options.init(.unchecked, harness.frame_cap);
    set.captp_version = .next;
    set.features = model.FeatureSet.full().forCaptpVersion(.next);
    return set;
}

test "a wait that ran out as room came back ends no one when the Host refuses again" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x98), @splat(0x99), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        var quiet_peer = test_host.init(allocator, @as([32]u8, @splat(0x9a)), options());
        defer quiet_peer.deinit();
        const quiet = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7311", &.{});
        try quiet_peer.ensureAdvertisedLocator("tcp");
        const dialed = try quiet_peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7311"));
        defer quiet_peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();

        // The quiet partner's hello waits until a drain is due.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
        try std.testing.expectEqual(patience_ms, server.progressMemory(1_000));
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        // Room comes back before that drain, which then ends no one.
        try server.setMemoryLimits(fixture.roomy);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen() and !quiet.sessionClosed());

        // The Host refuses again, and the hello's wait starts over.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
        try std.testing.expectEqual(patience_ms, server.progressMemory(20_000));
        // A shorter setting applies to the wait already being measured.
        server.opts.memory_patience_ms = 10;
        try std.testing.expectEqual(4, server.progressMemory(20_006));
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen() and !quiet.sessionClosed());

        try server.setMemoryLimits(fixture.roomy);
        try server.releaseSession(quiet);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a session that ended while its input waited ends no other" {
    const allocator = std.testing.allocator;
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x98), @splat(0x99), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        var quiet_peer = test_host.init(allocator, @as([32]u8, @splat(0x9a)), options());
        defer quiet_peer.deinit();
        const quiet = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7311", &.{});
        try quiet_peer.ensureAdvertisedLocator("tcp");
        const dialed = try quiet_peer.openDialedLocator(harness.tcpLocator("127.0.0.1:7311"));
        defer quiet_peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();

        // The quiet partner's hello waits, and then its transport ends.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
        try std.testing.expectEqual(patience_ms, server.progressMemory(1_000));
        _ = try server.transportClosed(quiet, "gone", .ended, 1_000);
        while (try server.nextAction()) |_| {}
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));

        // When the wait runs out no input waits, so nothing is due.
        try std.testing.expectEqual(-1, server.progressMemory(1_000 + patience_ms));
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen());

        try server.setMemoryLimits(fixture.roomy);
        try server.releaseSession(quiet);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a call the Host began with room is read at the next offer once it fits, though the Host still refuses new work" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xc1);
    const seed_b: [32]u8 = @splat(0xc2);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xc3, Host.Options.init(.unchecked, harness.frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xc4), Host.Options.init(.unchecked, harness.frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

        // A sealed call is two records, its length and then its body.
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(pair.a, "nothing");
        while (try pair.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try read.appendSlice(allocator, frame.bytes());
        }
        const first = 2 + std.mem.readInt(u16, read.items[0..2], .big);
        try std.testing.expect(first < read.items.len);

        // The Host begins the call with room. When the body arrives it
        // holds too much under its hard limit to serve the call, and the
        // record is open, so the Host keeps it.
        try b.feedBytes(pair.b, read.items[0..first]);
        try std.testing.expect(pair.b.room.front_started);
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held, .hard = held + 2048, .limit = held + 2048 + fixture.band });
        try b.feedBytes(pair.b, read.items[first..]);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.front_started and pair.b.room.awaits_room);
        try std.testing.expectEqual(0, pair.b.served.queuedOutboundBytes());
        try std.testing.expect(!b.hasRunnableWork());

        // The Host offers the call again each time the retry interval
        // passes. Short of room, the call is held again.
        try fixture.offerDue(&b, 1_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.awaits_room);
        try std.testing.expectEqual(0, pair.b.served.queuedOutboundBytes());
        // With room for the call and a reply as large as a frame, the next
        // offer reads it. The Host is still at its soft limit, which the
        // gathered call alone keeps it at.
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = held, .hard = fits, .limit = fits + fixture.band });
        try std.testing.expect(limit.refusesNew());
        try fixture.offerDue(&b, 2_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(!pair.b.room.awaits_room);
        try std.testing.expect(pair.b.served.queuedOutboundBytes() != 0 or (try pair.b.takeOutbound()) != null);
        try b.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "held input its embedder resumed leaves no wait behind" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xd5);
    const seed_b: [32]u8 = @splat(0xd6);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xd7, Host.Options.init(.unchecked, harness.frame_cap));
        defer a.deinit();
        var b = try Host.initLimited(&limit, seed_b, @splat(0xd8), Host.Options.init(.unchecked, harness.frame_cap));
        defer b.deinit();
        const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(pair.a, "nothing");
        while (try pair.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try read.appendSlice(allocator, frame.bytes());
        }
        const first = 2 + std.mem.readInt(u16, read.items[0..2], .big);

        // The Host keeps a call it began with room, and measures its wait.
        try b.feedBytes(pair.b, read.items[0..first]);
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held, .hard = held + 2048, .limit = held + 2048 + fixture.band });
        try b.feedBytes(pair.b, read.items[first..]);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.awaits_room);
        try std.testing.expect(b.progressMemory(1_000) > 0);

        // Its embedder resumes it once it fits, ahead of any drain. The
        // Host still refuses new work, and nothing waits any longer.
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = held, .hard = fits, .limit = fits + fixture.band });
        try pair.b.resumeFeed();
        try std.testing.expect(limit.refusesNew());
        // The offer that was timed comes due and finds nothing held.
        try std.testing.expectEqual(0, b.progressMemory(1_000 + patience_ms));
        while (try b.nextAction()) |_| {}
        try std.testing.expectEqual(-1, b.progressMemory(1_000 + patience_ms));
        try std.testing.expectEqual(-1, b.progressMemory(1_000 + 3 * patience_ms));
        try std.testing.expect(pair.b.sessionOpen());
        try b.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "input the Host holds itself keeps its wait when another session is ended" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xc5);
    const seed_b: [32]u8 = @splat(0xc6);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xc7, options());
        defer a.deinit();
        var server = try Host.initLimited(&limit, seed_b, @splat(0xc8), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        const kept = try sealed_pair.openSealedPair(allocator, &a, seed_a, &server, seed_b, null, null);

        // One partner's unread answers fill the server.
        for (0..60) |_| {
            _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
            while (try client.nextAction()) |_| {}
            while (try opened.pair.a.takeOutbound()) |taken| {
                var call = taken;
                defer call.deinit();
                try server.feed(opened.pair.b, call.view());
            }
        }
        while (try server.nextAction()) |_| {}
        try std.testing.expect(Host.sessionHeldBytes(opened.pair.b) > Host.sessionHeldBytes(kept.b));

        // A sealed partner's call arrives while the server refuses. Its
        // records are open, so the server keeps it, and its partner sends
        // nothing more while it waits for the answer.
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(kept.a, "nothing");
        while (try kept.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try read.appendSlice(allocator, frame.bytes());
        }
        const full = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full + fixture.band });
        try server.feedBytes(kept.b, read.items);
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(kept.b.room.awaits_room);

        // The wait runs out and the session that holds the most is ended.
        try std.testing.expect(server.progressMemory(1_000) > 0);
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(opened.pair.b.sessionClosed());
        try std.testing.expect(kept.b.sessionOpen() and kept.b.room.awaits_room);
        // The Host reports the session it ended and the one still held.
        const standing = server.memoryStanding();
        try std.testing.expect(standing.refusing);
        try std.testing.expectEqual(@as(u32, 1), standing.sessions_held);
        try std.testing.expectEqual(@as(u64, 1), standing.counts.sessions_ended);

        // The kept call still waits, with nothing fed, so its wait starts
        // over and the Host goes on measuring it.
        try std.testing.expect(server.progressMemory(1_000 + patience_ms) > 0);
        try std.testing.expect(server.memory_state.waits);
        try server.setMemoryLimits(fixture.roomy);
        try fixture.drainResuming(&server, kept.b);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a sealed frame the Host had no memory to seal ends its wait when it leaves" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xd5);
    const seed_b: [32]u8 = @splat(0xd6);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xd7, options());
        defer a.deinit();
        var server = try Host.initLimited(&limit, seed_b, @splat(0xd8), options());
        defer server.deinit();
        const kept = try sealed_pair.openSealedPair(allocator, &a, seed_a, &server, seed_b, null, null);
        // The server owes its partner an answer.
        _ = try a.fetch(kept.a, "nothing");
        while (try kept.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try server.feedBytes(kept.b, frame.bytes());
        }
        while (try server.nextAction()) |_| {}

        // No byte is left for the frame's wire form, so the take is refused
        // and the session waits.
        const full = limit.allocated();
        try limit.setLimits(.{ .soft = 1, .hard = full + 1, .limit = full + 2 });
        // A second refusal of the same frame joins the wait the first began.
        for (0..2) |_| try std.testing.expectError(error.OutOfMemory, kept.b.takeOutbound());
        try std.testing.expect(kept.b.room.awaits_room and kept.b.room.wait == .buffer_since);
        try std.testing.expect(server.progressMemory(1_000) > 0);

        // The Host still refuses new work, and the frame now fits and leaves.
        try limit.setLimits(.{ .soft = 1, .hard = full + fixture.band, .limit = full + 2 * fixture.band });
        while (try server.nextAction()) |_| {}
        var left: usize = 0;
        while (try kept.b.takeOutbound()) |taken| : (left += 1) {
            var frame = taken;
            frame.deinit();
        }
        try std.testing.expect(left != 0);
        try std.testing.expectEqual(.idle, kept.b.room.wait);

        // Nothing waits, so the patience that would have run out ends no one.
        _ = server.progressMemory(1_000 + patience_ms);
        while (try server.nextAction()) |_| {}
        _ = server.progressMemory(1_001 + patience_ms);
        while (try server.nextAction()) |_| {}
        try std.testing.expect(kept.b.sessionOpen());
        try std.testing.expectEqual(@as(u64, 0), server.memoryStanding().counts.sessions_ended);
        try server.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

// Each step of a wait, held to the table the wait laws prove
// (`test/driver/memory_wait_laws/LAWS.bend`).
test "a session's wait takes the steps of the wait laws" {
    const Wait = driver.core.HostSession.Wait;
    const waits = [_]Wait{ .idle, .buffer_since, .buffer_through, .input_since, .input_through };
    const input_refused = [_]Wait{ .input_since, .input_since, .input_through, .input_since, .input_through };
    const buffer_refused = [_]Wait{ .buffer_since, .buffer_since, .buffer_through, .input_since, .input_through };
    const buffer_made = [_]Wait{ .idle, .idle, .idle, .input_since, .input_through };
    const measured = [_]Wait{ .idle, .buffer_through, .buffer_through, .input_through, .input_through };
    const restarted = [_]Wait{ .idle, .buffer_since, .idle, .input_since, .idle };
    const due = [_]bool{ false, false, true, false, true };
    for (waits, input_refused, buffer_refused, buffer_made, measured, restarted, due) |wait, refused, again, made, later, after, is_due| {
        try std.testing.expectEqual(refused, wait.inputRefused());
        try std.testing.expectEqual(again, wait.bufferRefused());
        try std.testing.expectEqual(made, wait.bufferMade());
        try std.testing.expectEqual(later, wait.measured());
        try std.testing.expectEqual(after, wait.restarted());
        try std.testing.expectEqual(is_due, wait.isDue());
    }
}

test "no session is ended when input the Host holds can be read as its wait runs out" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xb5);
    const seed_b: [32]u8 = @splat(0xb6);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x96)), options());
        defer client.deinit();
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xb7, options());
        defer a.deinit();
        var server = try Host.initLimited(&limit, seed_b, @splat(0xb8), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        const kept = try sealed_pair.openSealedPair(allocator, &a, seed_a, &server, seed_b, null, null);

        // One partner's unread answers fill the server.
        for (0..60) |_| {
            _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
            while (try client.nextAction()) |_| {}
            while (try opened.pair.a.takeOutbound()) |taken| {
                var call = taken;
                defer call.deinit();
                try server.feed(opened.pair.b, call.view());
            }
        }
        while (try server.nextAction()) |_| {}
        try std.testing.expect(Host.sessionHeldBytes(opened.pair.b) > Host.sessionHeldBytes(kept.b));

        // A sealed partner under its floor sends a call while the server
        // has no room for one under its hard limit. Its records are open,
        // so the server keeps it.
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(kept.a, "nothing");
        while (try kept.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try read.appendSlice(allocator, frame.bytes());
        }
        server.setMemorySessionFloor(1 << 30);
        const full = limit.allocated() + 2048;
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full + fixture.band });
        try server.feedBytes(kept.b, read.items);
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(kept.b.room.awaits_room);

        // The wait runs out. By then the Host has room under its hard
        // limit for the call, though it still refuses new work. The drain
        // that would end a session offers the call first, and it is read.
        try std.testing.expect(server.progressMemory(1_000) > 0);
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = 1, .hard = fits, .limit = fits + fixture.band });
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(limit.refusesNew());
        try std.testing.expect(!kept.b.room.awaits_room);
        try std.testing.expect(opened.pair.b.sessionOpen() and kept.b.sessionOpen());
        try std.testing.expectEqual(-1, server.progressMemory(1_000 + patience_ms));
        try server.setMemoryLimits(fixture.roomy);
        try fixture.drainResuming(&server, kept.b);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "input refused late in a wait that runs out joins the next one" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0xc5);
    const seed_b: [32]u8 = @splat(0xc6);
    var limit = try pressure.Allocator.init(allocator, fixture.roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x97)), options());
        defer client.deinit();
        var a = sealed_pair.sealedHost(allocator, seed_a, 0xc7, options());
        defer a.deinit();
        var server = try Host.initLimited(&limit, seed_b, @splat(0xc8), options());
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        const kept = try sealed_pair.openSealedPair(allocator, &a, seed_a, &server, seed_b, null, null);

        // One partner's unread answers fill the server.
        for (0..60) |_| {
            _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
            while (try client.nextAction()) |_| {}
            while (try opened.pair.a.takeOutbound()) |taken| {
                var call = taken;
                defer call.deinit();
                try server.feed(opened.pair.b, call.view());
            }
        }
        while (try server.nextAction()) |_| {}
        try std.testing.expect(Host.sessionHeldBytes(opened.pair.b) > Host.sessionHeldBytes(kept.b));

        // A sealed partner under its floor sends a call while the server
        // has no room for one under its hard limit. Its records are open,
        // so the server keeps it.
        var read: std.ArrayList(u8) = .empty;
        defer read.deinit(allocator);
        _ = try a.fetch(kept.a, "nothing");
        while (try kept.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try read.appendSlice(allocator, frame.bytes());
        }
        server.setMemorySessionFloor(1 << 30);
        const full = limit.allocated() + 2048;
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full + fixture.band });
        try server.feedBytes(kept.b, read.items);
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(kept.b.room.awaits_room);

        // The wait runs out. By then the Host has room under its hard
        // limit for the call, though it still refuses new work. The drain
        // that would end a session offers the call first, and it is read.
        try std.testing.expect(server.progressMemory(1_000) > 0);
        // Late in that wait the other partner's call is refused too.
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        while (try client.nextAction()) |_| {}
        var late = (try opened.pair.a.takeOutbound()).?;
        defer late.deinit();
        try std.testing.expectError(error.OutOfMemory, server.feed(opened.pair.b, late.view()));
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = 1, .hard = fits, .limit = fits + fixture.band });
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(limit.refusesNew());
        try std.testing.expect(!kept.b.room.awaits_room);
        try std.testing.expect(opened.pair.b.sessionOpen() and kept.b.sessionOpen());
        // The late call has waited a moment, so its wait is measured whole
        // from here and no session is ended for it yet.
        try std.testing.expectEqual(patience_ms, server.progressMemory(1_000 + patience_ms));
        while (try server.nextAction()) |_| {}
        try std.testing.expect(opened.pair.b.sessionOpen() and kept.b.sessionOpen());
        try server.setMemoryLimits(fixture.roomy);
        try fixture.drainResuming(&server, kept.b);
    }
    try std.testing.expectEqual(0, limit.allocated());
}
