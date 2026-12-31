//! The marks a Host keeps while it measures how long input has stayed
//! refused for memory. A wait that ended another way leaves nothing behind
//! that could end a session early.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");

const driver = glowcap.driver;
const Wait = driver.core.HostSession.Wait;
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

// The slot can outlive any number of pops, cancellations and compactions.
// Compare every hint with the answer for the remaining live queue.
test "any hint agrees with a full scan for an effect behind dials" {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @splat(0x97), options());
    defer host.deinit();
    const dial: driver.core.HostAction = .{ .dial = .{ .ticket = 1, .route_index = 0 } };
    for (0..16) |_| try host.actions.push(allocator, dial);
    const rows = host.actions.unpoppedMut();
    for (0..rows.len) |at| {
        rows[at] = .resume_work;
        for (0..rows.len + 2) |hint| {
            var slot = hint;
            try std.testing.expect(!driver.core.testing.onlyDialsQueued(&host, &slot));
            try std.testing.expectEqual(at, slot);
        }
        rows[at] = dial;
    }
    // An effect whose session has left cannot postpone the ending.
    rows[8] = .{ .flush = .from(1) };
    var slot: usize = 8;
    while (host.actions.peek() != null) {
        try std.testing.expect(driver.core.testing.onlyDialsQueued(&host, &slot));
        _ = host.actions.pop(allocator);
    }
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
        // Room comes back before that drain. Even a later refusal ends.
        opened.pair.b.bufferRefused(.read_buffer);
        try server.setMemoryLimits(fixture.roomy);
        while (try server.nextAction()) |_| {}
        try std.testing.expectEqual(0, server.memoryStanding().sessions_held);
        try std.testing.expect(opened.pair.b.sessionOpen() and !quiet.sessionClosed());

        // The Host refuses again, and the hello's wait starts over.
        try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
        try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
        try std.testing.expectEqual(patience_ms, server.progressMemory(20_000));
        // Observing room breaks continuous refusal even if the caller
        // still holds the same frame. Exercise both sides of expiry.
        try server.setMemoryPatience(10);
        var now: i64 = 20_000;
        for ([_]i64{ 1, 9, 10, 11 }) |elapsed| {
            try std.testing.expectEqual(@max(0, 10 - elapsed), server.progressMemory(now + elapsed));
            try server.setMemoryLimits(fixture.roomy);
            now += elapsed;
            try std.testing.expectEqual(-1, server.progressMemory(now));
            try server.setMemoryLimits(fixture.refusingFrom(limit.allocated()));
            try std.testing.expectError(error.OutOfMemory, server.feed(quiet, hello.view()));
            try std.testing.expectEqual(10, server.progressMemory(now));
        }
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
        try std.testing.expect(pair.b.wire.front_started);
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held, .hard = held + 2048, .limit = held + 2048 + fixture.band });
        try b.feedBytes(pair.b, read.items[first..]);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.wire.front_started and pair.b.room.input);
        try std.testing.expectEqual(0, pair.b.served.queuedOutboundBytes());
        try std.testing.expect(!b.hasRunnableWork());

        // The Host offers the call again each time the retry interval
        // passes. Short of room, the call is held again.
        try fixture.offerDue(&b, 1_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(pair.b.room.input);
        try std.testing.expectEqual(0, pair.b.served.queuedOutboundBytes());
        // With room for the call and a reply as large as a frame, the next
        // offer reads it. The Host is still at its soft limit, which the
        // gathered call alone keeps it at.
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = held, .hard = fits, .limit = fits + fixture.band });
        try std.testing.expect(limit.refusesNew());
        try fixture.offerDue(&b, 2_000);
        try fixture.drainResuming(&b, pair.b);
        try std.testing.expect(!pair.b.room.input);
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
        try std.testing.expect(pair.b.room.input);
        try std.testing.expect(b.progressMemory(1_000) > 0);

        // Its embedder resumes it once it fits, ahead of any drain. The
        // Host still refuses new work, and nothing waits any longer.
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = held, .hard = fits, .limit = fits + fixture.band });
        try pair.b.resumeFeed();
        try std.testing.expect(limit.refusesNew());
        // Resume consumed the only held input. Its ordinary actions drain
        // without a second wake to offer bytes that have already gone.
        try std.testing.expect(!pair.b.room.held() and pair.b.room.wait.isIdle());
        try std.testing.expectEqual(0, b.memory_state.held);
        while (try b.nextAction()) |_| {}
        try std.testing.expectEqual(-1, b.progressMemory(1_000 + patience_ms));
        try std.testing.expectEqual(null, b.memoryDueMs(1_000 + patience_ms));
        try std.testing.expect(!b.hasRunnableWork());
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
        try std.testing.expect(kept.b.room.input);

        // The wait runs out and the session that holds the most is ended.
        try std.testing.expect(server.progressMemory(1_000) > 0);
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(opened.pair.b.sessionClosed());
        try std.testing.expect(kept.b.sessionOpen() and kept.b.room.input);
        // The Host reports the session it ended and the one still held.
        const standing = server.memoryStanding();
        try std.testing.expect(standing.refusing);
        try std.testing.expectEqual(@as(u32, 1), standing.sessions_held);
        try std.testing.expectEqual(@as(u64, 1), standing.counts.sessions_ended);

        // The close retires the sample. Only the retry clock is running
        // until the next refusal, however often the driver asks.
        const now = 1_000 + patience_ms;
        for (0..driver.core.memory_retry_ms) |elapsed| {
            const ms: i64 = @intCast(elapsed);
            try std.testing.expectEqual(driver.core.memory_retry_ms - ms, server.progressMemory(now + ms));
            try std.testing.expect(server.memory_state.wait == .idle);
        }
        try std.testing.expectEqual(0, server.progressMemory(now + driver.core.memory_retry_ms));
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(server.progressMemory(now + driver.core.memory_retry_ms) > 0);
        try std.testing.expect(server.memory_state.wait == .measuring);
        try server.setMemoryLimits(fixture.roomy);
        try fixture.drainResuming(&server, kept.b);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

test "a sealed frame the Host had no memory to seal ends its wait when it leaves" {
    for ([_]bool{ false, true }) |already_offered| {
        try expectLastWrite(already_offered, true);
        try expectLastWrite(already_offered, false);
    }
}

fn expectLastWrite(already_offered: bool, runs: bool) !void {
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
        try std.testing.expect(kept.b.room.output and kept.b.room.wait == Wait{ .write_buffer = .since });
        try std.testing.expect(server.progressMemory(1_000) > 0);
        // The first clock reading can free the receive scratch. Keep
        // the writer short even after that reclaim.
        const remaining = limit.allocated();
        try limit.setLimits(.{ .soft = 1, .hard = remaining + 1, .limit = remaining + 2 });
        // A refusal after the wait was measured leaves it measured, so a
        // frame that never fits runs the patience out.
        const measured = kept.b.room.wait;
        try std.testing.expect(measured != Wait{ .write_buffer = .since });
        try std.testing.expectError(error.OutOfMemory, kept.b.takeOutbound());
        try std.testing.expect(kept.b.room.wait == measured);
        try std.testing.expectEqual(1, server.memoryStanding().sessions_held);

        // A retry may already have queued the flush before expiry.
        if (already_offered) {
            try std.testing.expectEqual(0, server.progressMemory(1_000 + driver.core.memory_retry_ms));
            try std.testing.expect((try server.peekAction()).? == .flush);
            try std.testing.expect(!kept.b.room.output);
        }
        // The buffer fits at expiry. A batching embedder pops to the
        // scheduling boundary before running any of the offered writes.
        try limit.setLimits(.{ .soft = 1, .hard = full + fixture.band, .limit = full + 2 * fixture.band });
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        const interval: i64 = driver.core.memory_retry_ms;
        const sent = 1_000 + patience_ms + (if (already_offered) interval else 0);
        var offered = false;
        while (true) {
            const next = try server.peekAction() orelse return error.MissingWriteBoundary;
            if (next == .resume_work) {
                // Delivery can take a full interval. A peek, even across
                // a clock reading, cannot spend the writer's turn.
                try std.testing.expectEqual(0, server.progressMemory(sent));
                try std.testing.expect((try server.peekAction()).? == .resume_work);
                try std.testing.expect((try server.nextAction()).? == .resume_work);
                break;
            }
            switch ((try server.nextAction()).?) {
                .flush => |handle| {
                    try std.testing.expectEqual(kept.b.peer_handle, handle);
                    kept.b.resumeAtDrain();
                    offered = true;
                },
                .close => return error.ClosedBeforeWrite,
                else => {},
            }
        }
        try std.testing.expect(offered and kept.b.sessionOpen());
        // Another drain can run before the scheduled writer, even
        // after the embedder yielded. A pop alone proves no retry.
        for (0..3) |_| {
            try std.testing.expect(try server.nextAction() == null);
            try std.testing.expect(kept.b.sessionOpen());
        }
        try std.testing.expectEqual(sent, server.memoryDueMs(sent).?);
        try std.testing.expectEqual(interval, server.progressMemory(sent));
        try std.testing.expectEqual(sent + interval, server.memoryDueMs(sent).?);
        try std.testing.expectEqual(1, server.progressMemory(sent + interval - 1));
        if (!runs) {
            // A missing writer cannot keep the session alive forever.
            try std.testing.expectEqual(0, server.progressMemory(sent + interval));
            while (try server.nextAction()) |_| {}
            try std.testing.expectEqual(1, server.memoryStanding().counts.sessions_ended);
            return;
        }
        var left: usize = 0;
        while (try kept.b.takeOutbound()) |taken| : (left += 1) {
            var frame = taken;
            frame.deinit();
        }
        try std.testing.expect(left != 0);
        try std.testing.expect(kept.b.room.wait.isIdle());
        try std.testing.expectEqual(0, server.memoryStanding().sessions_held);

        // Nothing waits, so the patience that would have run out ends no one.
        _ = server.progressMemory(sent + interval);
        while (try server.nextAction()) |_| {}
        _ = server.progressMemory(sent + interval + 1);
        while (try server.nextAction()) |_| {}
        // The offer the refusal asked for finds no frame, and starts no wait.
        for (2..5) |patiences| {
            _ = server.progressMemory(1_000 + @as(i64, @intCast(patiences)) * patience_ms);
            while (try server.nextAction()) |_| {}
            try std.testing.expect(try kept.b.takeOutbound() == null);
        }
        try std.testing.expect(kept.b.sessionOpen());
        try std.testing.expectEqual(@as(u64, 0), server.memoryStanding().counts.sessions_ended);
        try server.setMemoryLimits(fixture.roomy);
    }
    try std.testing.expectEqual(0, limit.allocated());
}

// Each cause of a wait takes the steps the wait laws prove, and a session's
// wait is its three causes, each stepped by itself
// (`test/driver/memory_wait_laws/LAWS.bend`).
test "a session's wait takes the steps of the wait laws" {
    const Mark = Wait.Mark;
    const marks = [_]Mark{ .none, .since, .through };
    const causes = [_]Wait.Cause{ .input, .read_buffer, .write_buffer };
    for (causes) |cause| {
        for (causes) |other| {
            // A refusal begins its own cause's wait and never starts one over.
            const refused = [_]Mark{ if (other == cause) .since else .none, .since, .through };
            for (marks, refused) |mark, next| try std.testing.expectEqual(next, mark.after(cause, .{ .refused = other }));
            // An end is the end of its own cause and of no other.
            for (marks) |mark| try std.testing.expectEqual(if (other == cause) .none else mark, mark.after(cause, .{ .ended = other }));
        }
        for (marks, [_]Mark{ .none, .through, .through }, [_]Mark{ .none, .since, .none }) |mark, measured, restarted| {
            // A frame read takes the input and its read buffer, and output still waits.
            try std.testing.expectEqual(if (cause == .write_buffer) mark else .none, mark.after(cause, .frame_read));
            try std.testing.expectEqual(measured, mark.after(cause, .measured));
            try std.testing.expectEqual(restarted, mark.after(cause, .restarted));
            try std.testing.expectEqual(.none, mark.after(cause, .stopped));
        }
    }
    const events = [_]Wait.Event{ .{ .refused = .input }, .{ .refused = .read_buffer }, .{ .refused = .write_buffer }, .{ .ended = .input }, .{ .ended = .read_buffer }, .{ .ended = .write_buffer }, .frame_read, .measured, .restarted, .stopped };
    for (marks) |input| for (marks) |read_buffer| for (marks) |write_buffer| {
        const wait: Wait = .{ .input = input, .read_buffer = read_buffer, .write_buffer = write_buffer };
        try std.testing.expectEqual(input, wait.mark(.input));
        try std.testing.expectEqual(read_buffer, wait.mark(.read_buffer));
        try std.testing.expectEqual(write_buffer, wait.mark(.write_buffer));
        try std.testing.expectEqual(input == .through or read_buffer == .through or write_buffer == .through, wait.isDue());
        try std.testing.expectEqual(input == .none and read_buffer == .none and write_buffer == .none, wait.isIdle());
        for (events) |event| {
            const next = wait.after(event);
            for (causes) |cause| try std.testing.expectEqual(wait.mark(cause).after(cause, event), next.mark(cause));
        }
    };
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
        try server.setMemorySessionFloor(1 << 30);
        const full = limit.allocated() + 2048;
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full + fixture.band });
        try server.feedBytes(kept.b, read.items);
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(kept.b.room.input);

        // The wait runs out. By then the Host has room under its hard
        // limit for the call, though it still refuses new work. The drain
        // that would end a session offers the call first, and it is read.
        try std.testing.expect(server.progressMemory(1_000) > 0);
        const fits = limit.allocated() + fixture.band;
        try limit.setLimits(.{ .soft = 1, .hard = fits, .limit = fits + fixture.band });
        try std.testing.expectEqual(0, server.progressMemory(1_000 + patience_ms));
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(limit.refusesNew());
        try std.testing.expect(!kept.b.room.input);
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
        try server.setMemorySessionFloor(1 << 30);
        const full = limit.allocated() + 2048;
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full + fixture.band });
        try server.feedBytes(kept.b, read.items);
        try fixture.drainResuming(&server, kept.b);
        try std.testing.expect(kept.b.room.input);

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
        try std.testing.expect(!kept.b.room.input);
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
