//! `HostSession.inboundResumable`: whether the session holds input whole
//! enough for `resumeFeed` to move. It is true exactly when a resume
//! dispatches or refuses something, and false for the front of a frame whose
//! rest the transport has yet to deliver. It disregards the waterline: while
//! the session is pressured (`outboundPressured`) it stays true and a resume
//! refuses `OutboundBackpressure` before moving anything.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const sealed_pair = @import("../../support/sealed_pair.zig");
const harness = @import("harness.zig");
const metrics = @import("../../support/alloc_metrics.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const stream_framing = glowcap.foundation.stream_framing;

const frame_cap = 4096;

const Held = struct {
    /// What `inboundResumable` answered.
    resumable: bool,
    /// Whether `resumeFeed` consumed tail bytes or refused them.
    moved: bool,
};

/// Hold `bytes` in a fresh session's tail, ask the question, then resume.
fn hold(bytes: []const u8) !Held {
    const allocator = std.testing.allocator;
    var host = test_host.init(allocator, @as([32]u8, @splat(0x31)), Host.Options.init(.unchecked, frame_cap));
    defer host.deinit();
    try host.ensureAdvertisedLocator("tcp");
    const session = try host.openDialedLocator(.{
        .transport = "tcp",
        .designator = "127.0.0.1:7171",
        .hints = glowcap.ocapn.model.Hints.emptyFalse(),
    });
    try session.feed_tail.absorbBytes(allocator, bytes);
    const resumable = session.inboundResumable();
    var refusal: ?anyerror = null;
    session.resumeFeed() catch |err| {
        refusal = err;
    };
    return .{ .resumable = resumable, .moved = refusal != null or session.feed_tail.len != bytes.len };
}

test "a tail is resumable exactly when a resume consumes or refuses its front" {
    const cases = [_]struct { bytes: []const u8, resumable: bool }{
        .{ .bytes = "", .resumable = false },
        // The front of a frame whose rest has not arrived.
        .{ .bytes = "3", .resumable = false },
        .{ .bytes = "3:", .resumable = false },
        .{ .bytes = "3:ab", .resumable = false },
        // A whole frame, alone and ahead of a partial one.
        .{ .bytes = "3:abc", .resumable = true },
        .{ .bytes = "3:abc4:de", .resumable = true },
        // A malformed prefix, an overflowing length, and an oversize frame.
        .{ .bytes = "x", .resumable = true },
        .{ .bytes = "03:abc", .resumable = true },
        .{ .bytes = "99999999999999999999:", .resumable = true },
        .{ .bytes = "4097:", .resumable = true },
    };
    for (cases) |case| {
        const held = try hold(case.bytes);
        errdefer std.debug.print("tail {s}\n", .{case.bytes});
        try std.testing.expectEqual(case.resumable, held.resumable);
        try std.testing.expectEqual(held.resumable, held.moved);
    }
}

test "a sealed session is resumable for a whole staged record and not for part of one" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x41);
    const seed_b: [32]u8 = @splat(0x42);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x43, Host.Options.init(.unchecked, frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x44, Host.Options.init(.unchecked, frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try pair.a.sealed.?.sealBytes(allocator, &wire, "one record");
    const record_len = wire.items.len;
    try pair.a.sealed.?.sealBytes(allocator, &wire, "another record");

    const channel = pair.b.sealed.?;
    try std.testing.expect(!pair.b.inboundResumable());
    // Every cut inside the first record leaves only its front.
    for (1..record_len) |cut| {
        try channel.park(allocator, wire.items[0..cut]);
        try std.testing.expect(!pair.b.inboundResumable());
        channel.staged.truncate(0);
    }
    try channel.park(allocator, wire.items[0..record_len]);
    try std.testing.expect(pair.b.inboundResumable());
    channel.staged.truncate(0);
    try channel.park(allocator, wire.items[0 .. record_len + 3]);
    try std.testing.expect(pair.b.inboundResumable());
    channel.staged.truncate(0);
    try std.testing.expect(!pair.b.inboundResumable());
}

/// An open pair whose acceptor holds one whole fetch frame in its tail and
/// has queued outbound at its waterline.
const PressuredPair = struct {
    client: Host,
    server: Host,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    pair: harness.Pair = undefined,

    fn open(self: *PressuredPair, allocator: std.mem.Allocator) !void {
        self.client = test_host.init(allocator, @as([32]u8, @splat(0x51)), Host.Options.init(.unchecked, frame_cap));
        errdefer self.client.deinit();
        self.server = test_host.init(allocator, @as([32]u8, @splat(0x52)), Host.Options.init(.unchecked, frame_cap));
        errdefer self.server.deinit();
        errdefer self.dials.deinit(allocator);
        self.pair = try harness.openPair(allocator, &self.client, &self.server, "127.0.0.1:7172", &self.dials);
        // The acceptor's own fetch leaves a frame queued, and a waterline at
        // its bytes puts it at the line.
        _ = try self.server.fetch(self.pair.b, "nothing");
        self.pair.b.served.port.peer.outbound_budget = self.pair.b.served.queuedOutboundBytes();
        try std.testing.expect(self.pair.b.outboundPressured());
        // The dialer's fetch is the whole frame the acceptor holds.
        _ = try self.client.fetch(self.pair.a, "nothing");
        var frame = (try self.pair.a.takeOutbound()) orelse return error.NoFrame;
        defer frame.deinit();
        var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try self.pair.b.feed_tail.absorbBytes(allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
        try self.pair.b.feed_tail.absorbBytes(allocator, frame.bytes());
    }

    fn deinit(self: *PressuredPair, allocator: std.mem.Allocator) void {
        self.dials.deinit(allocator);
        self.server.deinit();
        self.client.deinit();
    }

    /// Take every queued outbound frame and lift the waterline.
    fn drain(self: *PressuredPair) !void {
        while (try self.pair.b.takeOutbound()) |frame| {
            var owned = frame;
            owned.deinit();
        }
        self.pair.b.served.port.peer.outbound_budget = 1 << 20;
    }
};

/// Queue a few of `session`'s own fetches and put its waterline one byte
/// above them: the session is below the line, and any answer it admits
/// crosses it. The line is the Peer's budget, which also admits producers,
/// so a line under the answer's charge would refuse the answer instead.
fn setWaterlineOverQueue(host: *Host, session: *driver.core.HostSession) !void {
    for (0..4) |_| _ = try host.fetch(session, "nothing");
    session.served.port.peer.outbound_budget = session.served.queuedOutboundBytes() + 1;
}

test "a pressured session holds a whole frame in its tail and resumes it once the outbound drains" {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    const session = held.pair.b;
    const tail = session.feed_tail.len;
    const queued = session.served.queuedOutboundBytes();
    try std.testing.expect(tail != 0);

    try std.testing.expect(session.inboundResumable());
    try std.testing.expect(session.outboundPressured());
    try std.testing.expectError(error.OutboundBackpressure, session.resumeFeed());
    try std.testing.expectEqual(tail, session.feed_tail.len);
    try std.testing.expectEqual(queued, session.served.queuedOutboundBytes());
    try std.testing.expect(session.sessionOpen());

    try held.drain();
    try std.testing.expect(session.inboundResumable());
    try std.testing.expect(!session.outboundPressured());
    try session.resumeFeed();
    try std.testing.expectEqual(@as(usize, 0), session.feed_tail.len);
}

test "dropping an empty queue asks for no flush, though the session still holds input" {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    const session = held.pair.b;

    // The held frame waits for the queue, and the first drop relieves it,
    // so its wake hands out the flush.
    session.flow.feed_resume_pending = true;
    session.dropQueuedOutput();
    var flushes: usize = 0;
    while (try held.server.nextAction()) |_| flushes += 1;
    try std.testing.expect(flushes != 0);

    // Nothing is queued now, so a second drop relieves nothing. A flush for
    // it would drop again, and the drain that ran it would never end.
    try std.testing.expect(session.flow.feed_resume_pending and session.inboundResumable());
    session.dropQueuedOutput();
    try std.testing.expectEqual(null, try held.server.nextAction());
}

test "a pressured session with nothing held resumes as a no-op" {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    held.pair.b.feed_tail.truncate(0);
    try std.testing.expect(!held.pair.b.inboundResumable());
    try held.pair.b.resumeFeed();
}

test "a pressured session holding only part of a frame resumes as a no-op that moves nothing" {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    const session = held.pair.b;
    session.feed_tail.truncate(0);
    var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
    try session.feed_tail.absorbBytes(allocator, stream_framing.renderPrefix(&prefix, 64));
    const tail = session.feed_tail.len;
    const queued = session.served.queuedOutboundBytes();
    try std.testing.expect(session.outboundPressured());
    try std.testing.expect(!session.inboundResumable());
    try session.resumeFeed();
    try std.testing.expectEqual(tail, session.feed_tail.len);
    try std.testing.expectEqual(queued, session.served.queuedOutboundBytes());
}

test "a pressured sealed session holds a staged record until the outbound drains and then dispatches it" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x41);
    const seed_b: [32]u8 = @splat(0x42);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x43, Host.Options.init(.unchecked, frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x44, Host.Options.init(.unchecked, frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    // The record carries one whole fetch frame, cut from a plain pair, which
    // has the same bytes once open.
    var plain: PressuredPair = .{ .client = undefined, .server = undefined };
    try plain.open(allocator);
    defer plain.deinit(allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try pair.a.sealed.?.sealBytes(allocator, &wire, plain.pair.b.feed_tail.bytes());
    const channel = pair.b.sealed.?;
    try channel.park(allocator, wire.items);
    try std.testing.expect(pair.b.inboundResumable());

    _ = try b.fetch(pair.b, "nothing");
    pair.b.served.port.peer.outbound_budget = pair.b.served.queuedOutboundBytes();
    try std.testing.expect(pair.b.outboundPressured());
    try std.testing.expect(pair.b.inboundResumable());
    try std.testing.expectError(error.OutboundBackpressure, pair.b.resumeFeed());
    try std.testing.expect(channel.hasStagedInbound());

    while (try pair.b.takeOutbound()) |frame| {
        var owned = frame;
        owned.deinit();
    }
    pair.b.served.port.peer.outbound_budget = 1 << 20;
    try std.testing.expect(!pair.b.outboundPressured());
    try std.testing.expect(pair.b.inboundResumable());
    try std.testing.expectEqual(@as(usize, 0), pair.b.served.queuedOutboundBytes());

    // The resume dispatches the fetch, whose answer is queued outbound.
    try pair.b.resumeFeed();
    try std.testing.expect(!channel.hasStagedInbound());
    try std.testing.expect(pair.b.served.queuedOutboundBytes() != 0);
}

test "a sealed session whose tail resume reaches the waterline succeeds and holds its staged record" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x45);
    const seed_b: [32]u8 = @splat(0x46);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x47, Host.Options.init(.unchecked, frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x48, Host.Options.init(.unchecked, frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    // The acceptor holds one whole fetch frame in its tail and one staged
    // record behind it. Answering the fetch brings its outbound to the
    // waterline, which it was below on entry.
    // The frame is a plain pair's fetch, which has the same bytes once open.
    var plain: PressuredPair = .{ .client = undefined, .server = undefined };
    try plain.open(allocator);
    defer plain.deinit(allocator);
    try pair.b.feed_tail.absorbBytes(allocator, plain.pair.b.feed_tail.bytes());
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try pair.a.sealed.?.sealBytes(allocator, &wire, "one record");
    const channel = pair.b.sealed.?;
    try channel.park(allocator, wire.items);
    try setWaterlineOverQueue(&b, pair.b);
    try std.testing.expect(!pair.b.outboundPressured());
    try std.testing.expect(pair.b.inboundResumable());

    try pair.b.resumeFeed();
    try std.testing.expect(pair.b.outboundPressured());
    try std.testing.expect(channel.hasStagedInbound());
    try std.testing.expect(pair.b.inboundResumable());
    // The drain that makes room is cued to move the staged record.
    try std.testing.expect(pair.b.flow.feed_resume_pending);
    try std.testing.expectError(error.OutboundBackpressure, pair.b.resumeFeed());

    // A drain that leaves the session at its waterline resumes once, moves
    // nothing, and ends with the cue kept for the drain that makes room.
    pair.b.served.port.peer.outbound_budget = 0;
    while (try pair.b.takeTransportOutbound()) |outbound| {
        var payload = outbound.payload;
        payload.deinit();
    }
    try std.testing.expect(pair.b.outboundPressured());
    try std.testing.expect(channel.hasStagedInbound());
    try std.testing.expect(pair.b.flow.feed_resume_pending);

    // That drain asks for no other, so the action queue goes quiet while
    // the session stays at its waterline.
    var flushes: usize = 0;
    while (try b.nextAction()) |action| {
        if (action != .flush) continue;
        flushes += 1;
        try std.testing.expect(flushes < 8);
        while (try pair.b.takeTransportOutbound()) |outbound| {
            var payload = outbound.payload;
            payload.deinit();
        }
    }
    try std.testing.expect(pair.b.flow.feed_resume_pending);
}

test "a pressured sealed session holding only part of a staged record resumes as a no-op" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x49);
    const seed_b: [32]u8 = @splat(0x4a);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x4b, Host.Options.init(.unchecked, frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x4c, Host.Options.init(.unchecked, frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try pair.a.sealed.?.sealBytes(allocator, &wire, "one record");
    const channel = pair.b.sealed.?;
    try channel.park(allocator, wire.items[0 .. wire.items.len - 1]);
    try std.testing.expect(channel.hasStagedInbound());
    try std.testing.expect(!pair.b.inboundResumable());
    _ = try b.fetch(pair.b, "nothing");
    pair.b.served.port.peer.outbound_budget = pair.b.served.queuedOutboundBytes();
    try std.testing.expect(pair.b.outboundPressured());

    // Nothing resumable is held, so the entry check passes. Feeding the
    // partial record would refuse as backpressure, so the call must not.
    const staged = channel.staged.len;
    try pair.b.resumeFeed();
    try std.testing.expectEqual(staged, channel.staged.len);
}

test "a sealed session whose staged feed reaches the waterline leaves the whole frames in its tail for the next call to refuse" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x4d);
    const seed_b: [32]u8 = @splat(0x4e);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x4f, Host.Options.init(.unchecked, frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x50, Host.Options.init(.unchecked, frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    // Two whole fetch frames from a plain pair, which have the same bytes
    // once open, ride one sealed record.
    var plain: PressuredPair = .{ .client = undefined, .server = undefined };
    try plain.open(allocator);
    defer plain.deinit(allocator);
    var plaintext: std.ArrayList(u8) = .empty;
    defer plaintext.deinit(allocator);
    try plaintext.appendSlice(allocator, plain.pair.b.feed_tail.bytes());
    _ = try plain.client.fetch(plain.pair.a, "nothing");
    var frame = (try plain.pair.a.takeOutbound()) orelse return error.NoFrame;
    defer frame.deinit();
    var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
    try plaintext.appendSlice(allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
    try plaintext.appendSlice(allocator, frame.bytes());

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try pair.a.sealed.?.sealBytes(allocator, &wire, plaintext.items);
    const channel = pair.b.sealed.?;
    try channel.park(allocator, wire.items);
    try setWaterlineOverQueue(&b, pair.b);
    try std.testing.expect(!pair.b.outboundPressured());
    try std.testing.expectEqual(@as(usize, 0), pair.b.feed_tail.len);

    // The record's first frame answers into the waterline, so the second
    // waits in the tail, and this call does not resume it.
    try pair.b.resumeFeed();
    try std.testing.expect(pair.b.outboundPressured());
    try std.testing.expect(!channel.hasStagedInbound());
    const tail = pair.b.feed_tail.len;
    try std.testing.expect(tail != 0);
    try std.testing.expectError(error.OutboundBackpressure, pair.b.resumeFeed());
    try std.testing.expectEqual(tail, pair.b.feed_tail.len);
}

test "a sealed feed whose first record reaches the waterline keeps the next record staged until the drain opens it" {
    const allocator = std.testing.allocator;
    const seed_a: [32]u8 = @splat(0x61);
    const seed_b: [32]u8 = @splat(0x62);
    var a = sealed_pair.sealedHost(allocator, seed_a, 0x63, Host.Options.init(.unchecked, frame_cap));
    defer a.deinit();
    var b = sealed_pair.sealedHost(allocator, seed_b, 0x64, Host.Options.init(.unchecked, frame_cap));
    defer b.deinit();
    const pair = try sealed_pair.openSealedPair(allocator, &a, seed_a, &b, seed_b, null, null);

    // Two whole fetch frames from a plain pair, which have the same bytes
    // once open, each ride their own sealed record in one chunk.
    var plain: PressuredPair = .{ .client = undefined, .server = undefined };
    try plain.open(allocator);
    defer plain.deinit(allocator);
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(allocator);
    try pair.a.sealed.?.sealBytes(allocator, &wire, plain.pair.b.feed_tail.bytes());
    _ = try plain.client.fetch(plain.pair.a, "nothing");
    var frame = (try plain.pair.a.takeOutbound()) orelse return error.NoFrame;
    defer frame.deinit();
    var second: std.ArrayList(u8) = .empty;
    defer second.deinit(allocator);
    var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
    try second.appendSlice(allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
    try second.appendSlice(allocator, frame.bytes());
    try pair.a.sealed.?.sealBytes(allocator, &wire, second.items);
    try setWaterlineOverQueue(&b, pair.b);
    try std.testing.expect(!pair.b.outboundPressured());

    // The first record's fetch answers into the waterline, so the second
    // record waits as ciphertext for a later resume.
    try b.feedBytes(pair.b, wire.items);
    try std.testing.expect(pair.b.outboundPressured());
    try std.testing.expect(pair.b.sealed.?.hasStagedInbound());
    try std.testing.expectEqual(@as(usize, 0), pair.b.feed_tail.len);
    try std.testing.expectError(error.OutboundBackpressure, pair.b.resumeFeed());

    // Taking the queue makes room and opens nothing. It queues the session's
    // flush, and the drain that hands it out opens the staged record with no
    // further input from the partner.
    while (try pair.b.takeStreamOutbound()) |taken| {
        var packet = taken;
        packet.payload.deinit();
    }
    try std.testing.expect(pair.b.sealed.?.hasStagedInbound());
    try harness.resumeAtFlush(&b, pair.b);
    try std.testing.expect(!pair.b.sealed.?.hasStagedInbound());
    try std.testing.expect(!pair.b.inboundResumable());
}

test "a held malformed tail ends its session once, with the decode abort and the decode cause alone" {
    const allocator = std.testing.allocator;
    var retained: metrics.LiveBytesAllocator = .{ .backing = allocator };
    var client = test_host.init(allocator, @as([32]u8, @splat(0x61)), Host.Options.init(.unchecked, frame_cap));
    defer client.deinit();
    var server = test_host.init(allocator, @as([32]u8, @splat(0x62)), Host.Options.init(.unchecked, frame_cap));
    defer server.deinit();
    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    defer dials.deinit(allocator);
    const pair = try harness.openPair(allocator, &client, &server, "127.0.0.1:7173", &dials);
    const session = pair.b;
    // The terminal flush must leave earlier queued input for teardown.
    _ = try client.fetch(pair.a, "nothing");
    var offered = (try pair.a.takeOutbound()) orelse return error.NoFrame;
    defer offered.deinit();
    const queued = try glowcap.ocapn.engine.ownedFrameFromView(retained.allocator(), offered.view());
    try session.served.port.peer.feedOwned(queued);
    const queued_bytes = retained.liveBytes();
    try std.testing.expect(queued_bytes > 0);
    driver.core.testing.markDirty(&server, session.peer_handle);
    try session.feed_tail.absorbBytes(allocator, "x");

    try std.testing.expectError(error.SessionCondemned, session.resumeFeed());
    try server.progressSessionCloses(0);

    try std.testing.expect(session.isTerminating());
    const cause = session.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings("MalformedFrame", cause.error_name);
    try std.testing.expect(cause.secondary_error_name.text == null);
    try std.testing.expectEqual(@as(u8, 0), cause.secondary_error_count);

    const flush = (try server.nextAction()) orelse return error.NoFlushAction;
    try std.testing.expect(flush == .flush);
    try std.testing.expectEqual(session.peer_handle, flush.flush);
    var frames: usize = 0;
    while (try session.takeOutbound()) |sent_value| {
        var sent = sent_value;
        defer sent.deinit();
        frames += 1;
        // tolerant: the partner refuses what follows an abort, and what it
        // heard is asserted below.
        client.feed(pair.a, sent.view()) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), frames);
    const heard = pair.a.served.partnerAbort() orelse return error.NoAbortHeard;
    const table = glowcap.ocapn.engine.abort_projection.abortForError(error.MalformedFrame).?;
    try std.testing.expectEqual(table.kind, heard.kind);
    try std.testing.expectEqualStrings(table.message, heard.message);

    const close = (try server.nextAction()) orelse return error.NoCloseAction;
    try std.testing.expect(close == .close);
    try std.testing.expectEqual(session.peer_handle, close.close);
    try std.testing.expectEqual(queued_bytes, retained.liveBytes());
    try server.releaseSession(session);
    try std.testing.expectEqual(@as(u64, 0), retained.liveBytes());
}

test "closing an outbound-pressured stream retires its retained read wake" {
    try expectRetiredStreamWake(false);
    try expectRetiredStreamWake(true);
}

fn expectRetiredStreamWake(drain_before_progress: bool) !void {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    const session = held.pair.b;
    try held.drain();
    try setWaterlineOverQueue(&held.server, session);

    // There is already a full frame in the tail. The first reply fills the
    // outbound queue, so the second frame leaves a real resume wake.
    _ = try held.client.fetch(held.pair.a, "nothing");
    var frame = (try held.pair.a.takeOutbound()) orelse return error.NoFrame;
    defer frame.deinit();
    var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
    try session.feed_tail.absorbBytes(allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
    try session.feed_tail.absorbBytes(allocator, frame.bytes());
    try session.resumeFeed();
    try std.testing.expect(session.flow.feed_resume_pending);
    try std.testing.expect(session.outboundPressured());
    const retained_len = session.feed_tail.len;
    try std.testing.expect(retained_len != 0);

    try held.server.beginSessionClose(session, .cancel, 0);
    if (drain_before_progress) {
        while (try session.takeTransportOutbound()) |outbound| {
            var payload = outbound.payload;
            payload.deinit();
        }
        try std.testing.expectEqual(.cancel_pending, session.lifecyclePhase());
        try std.testing.expect(session.lastAbort() == null);
    }
    try held.server.progressSessionCloses(0);
    try std.testing.expect(session.isTerminating());

    // The byte-stream drain ends normally and only the scheduled cancellation
    // chooses the abort, even if transport writes ran first.
    const peer = session.served.port.peer;
    var aborts: usize = 0;
    while (try session.takeTransportOutbound()) |outbound| {
        var payload = outbound.payload;
        defer payload.deinit();
        const body = try glowcap.ocapn.engine.decodeBodyView(peer.inboundCodec(), peer.inboundProfile(), payload.view());
        if (body != .abort) continue;
        try std.testing.expectEqual(.normal_shutdown, body.abort.kind);
        aborts += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), aborts);
    try std.testing.expect(session.lastAbort() == null);
    try std.testing.expectEqual(retained_len, session.feed_tail.len);
    try std.testing.expect(!session.flow.feed_resume_pending);
    try std.testing.expect(!session.inboundResumable());
    driver.core.testing.markDirty(&held.server, session.peer_handle);
    try std.testing.expect(!session.control.flush_pending);
    try held.server.releaseSession(session);
}

test "a pending cancellation still owns shutdown after another failure is reported" {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    const session = held.pair.b;
    try held.server.beginSessionClose(session, .cancel, 0);
    driver.core.testing.endSession(&held.server, session, error.MalformedFrame);
    try std.testing.expectEqual(.cancel_pending, session.lifecyclePhase());
    const cause = session.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings("MalformedFrame", cause.error_name);
    try held.server.progressSessionCloses(0);
    try std.testing.expect(session.isTerminating());
}

test "a transport drain does not resume retained input after a direct feed abort" {
    const allocator = std.testing.allocator;
    var held: PressuredPair = .{ .client = undefined, .server = undefined };
    try held.open(allocator);
    defer held.deinit(allocator);
    const session = held.pair.b;
    try held.drain();
    try setWaterlineOverQueue(&held.server, session);

    // The valid first frame produces a reply at the waterline. The malformed
    // suffix then stays buffered behind the resume wake.
    try session.feed_tail.absorbBytes(allocator, "x");
    try session.resumeFeed();
    try std.testing.expect(session.flow.feed_resume_pending);
    try std.testing.expect(session.outboundPressured());

    // Make enough room for another read without polling outbound to empty.
    while (session.outboundPressured()) {
        const outbound = (try session.takeTransportOutbound()) orelse return error.NoFrame;
        var payload = outbound.payload;
        payload.deinit();
    }
    try std.testing.expect(session.flow.feed_resume_pending);
    try std.testing.expectError(error.MalformedFrame, held.server.feedBytes(session, "y"));
    try std.testing.expect(session.sessionClosed() and session.isTerminating());

    const peer = session.served.port.peer;
    const expected = glowcap.ocapn.engine.abort_projection.abortForError(error.MalformedFrame).?;
    var aborts: usize = 0;
    while (try session.takeTransportOutbound()) |outbound| {
        var payload = outbound.payload;
        defer payload.deinit();
        const body = try glowcap.ocapn.engine.decodeBodyView(peer.inboundCodec(), peer.inboundProfile(), payload.view());
        if (body != .abort) continue;
        try std.testing.expectEqual(expected.kind, body.abort.kind);
        aborts += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), aborts);
    try std.testing.expect(!session.inboundResumable());
    const cause = session.lastAbort() orelse return error.NoCauseRecorded;
    try std.testing.expectEqualStrings("MalformedFrame", cause.error_name);
    try std.testing.expectEqual(@as(u8, 0), cause.secondary_error_count);
    try held.server.releaseSession(session);
}
