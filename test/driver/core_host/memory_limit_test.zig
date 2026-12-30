//! The Host's memory limit. While the Host holds its soft limit or more, a
//! frame that starts work is held with nothing recorded, and a partner's
//! release is served, above the hard limit when it must be. An allocation by
//! other work past the hard limit fails the work that asked and leaves the
//! Host running. A Host under any limit never has more than the limit
//! allocated and gives all of it back.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const pressure = glowcap.foundation.pressure;
const stream_framing = glowcap.foundation.stream_framing;
const model = glowcap.ocapn.model;
const openWidgetPair = @import("vow/widget_pair.zig").open;
const frame_cap = harness.frame_cap;
const publishAndOpenAccepted = harness.publishAndOpenAccepted;
const tcpLocator = harness.tcpLocator;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const fixture = @import("memory_limit_fixture.zig");
const band = fixture.band;
const roomy = fixture.roomy;
const refusingFrom = fixture.refusingFrom;

/// An allocator that records the most bytes it has had allocated at once,
/// counted apart from the limit under test.
const Peak = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    most: usize = 0,
    allocations: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *Peak) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn moved(self: *Peak, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.most = @max(self.most, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.moved(0, len);
        self.allocations += 1;
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Peak = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, len, ra)) return false;
        self.moved(memory.len, len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(context));
        const next = self.child.rawRemap(memory, alignment, len, ra) orelse return null;
        self.moved(memory.len, len);
        return next;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Peak = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ra);
        self.moved(memory.len, 0);
    }
};

fn limited(limit: *pressure.Allocator, seed: u8) Host {
    const options = Host.Options.init(.unchecked, frame_cap);
    return Host.initLimited(limit, @splat(seed), @splat(seed ^ 0xff), options) catch unreachable;
}

fn unlimited(seed: u8) Host {
    return test_host.init(std.testing.allocator, @as([32]u8, @splat(seed)), Host.Options.init(.unchecked, frame_cap));
}

test "a Host holds a frame that starts work at its soft limit and reads it once it holds less" {
    var limit = try pressure.Allocator.init(std.testing.allocator, roomy);
    {
        var host = limited(&limit, 0x81);
        defer host.deinit();
        var peer = unlimited(0x82);
        defer peer.deinit();

        const accepted = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7301", &.{});
        const extra = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7302", &.{});
        try peer.ensureAdvertisedLocator("tcp");
        const dialed = try peer.openDialedLocator(tcpLocator("127.0.0.1:7301"));
        defer peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();

        // The soft limit is set to exactly what the Host holds at rest.
        const held = limit.allocated();
        try host.setMemoryLimits(refusingFrom(held));
        try expectError(error.OutOfMemory, host.feed(accepted, hello.view()));
        try std.testing.expect(!accepted.sessionOpen());
        try expectEqual(held, limit.allocated());

        // Releasing a session brings the Host under its soft limit, and the
        // same frame is read.
        try host.releaseSession(extra);
        try std.testing.expect(limit.allocated() < held);
        try host.feed(accepted, hello.view());
        try std.testing.expect(accepted.sessionOpen());
        try host.releaseSession(accepted);
    }
    try expectEqual(0, limit.allocated());
}

test "a frame gathered from pieces is held at the soft limit unless the Host began it with room" {
    var limit = try pressure.Allocator.init(std.testing.allocator, roomy);
    {
        var host = limited(&limit, 0x91);
        defer host.deinit();
        var peer = unlimited(0x92);
        defer peer.deinit();

        const accepted = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7331", &.{});
        const other = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7332", &.{});
        try peer.ensureAdvertisedLocator("tcp");
        const dialed = try peer.openDialedLocator(tcpLocator("127.0.0.1:7331"));
        defer peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        const prefix = stream_framing.renderPrefix(&prefix_buffer, hello.bytes().len);
        const half = hello.bytes().len / 2;

        // Bytes are gathered at the limit, because what a frame is shows
        // only once it is whole. This one starts a session, so its last
        // piece is refused. The first refusal leaves the tail room for the
        // frame, and feeding it again keeps nothing more.
        const held = limit.allocated();
        try host.setMemoryLimits(refusingFrom(held));
        try host.feedBytes(other, prefix);
        try host.feedBytes(other, hello.bytes()[0..half]);
        try expectError(error.OutOfMemory, host.feedBytes(other, hello.bytes()[half..]));
        const kept = limit.allocated();
        for (0..3) |_| {
            try expectError(error.OutOfMemory, host.feedBytes(other, hello.bytes()[half..]));
            try expectEqual(kept, limit.allocated());
        }
        // The held frame is not read again while the Host refuses. Bytes
        // that would end the session if they were read are refused the same.
        const junk: [frame_cap]u8 = @splat(0xff);
        try expectError(error.OutOfMemory, host.feedBytes(other, junk[0 .. hello.bytes().len - half]));
        try expectEqual(kept, limit.allocated());
        try std.testing.expect(!other.sessionOpen());

        // A frame the Host began with room is started work. Its own front
        // is what now keeps the Host at the soft limit, and it is still read.
        try host.setMemoryLimits(roomy);
        try host.feedBytes(accepted, prefix);
        try host.feedBytes(accepted, hello.bytes()[0..half]);
        try host.setMemoryLimits(refusingFrom(limit.allocated()));
        try host.feedBytes(accepted, hello.bytes()[half..]);
        try std.testing.expect(accepted.sessionOpen());
        try std.testing.expect(!other.sessionOpen());
    }
    try expectEqual(0, limit.allocated());
}

test "the bytes that bring a Host to its soft limit begin started work" {
    var limit = try pressure.Allocator.init(std.testing.allocator, roomy);
    {
        var host = limited(&limit, 0x91);
        defer host.deinit();
        var peer = unlimited(0x92);
        defer peer.deinit();
        const accepted = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7331", &.{});
        try peer.ensureAdvertisedLocator("tcp");
        const dialed = try peer.openDialedLocator(tcpLocator("127.0.0.1:7331"));
        defer peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();
        var front_buffer: [stream_framing.prefix_buffer_bytes + frame_cap]u8 = undefined;
        const prefix = stream_framing.renderPrefix(front_buffer[0..stream_framing.prefix_buffer_bytes], hello.bytes().len);
        const half = hello.bytes().len / 2;
        @memcpy(front_buffer[prefix.len..][0..half], hello.bytes()[0..half]);

        // The front of the frame was kept with room, though keeping it is
        // what made the Host refuse. Were it new work when whole, the frame
        // would hold itself.
        try host.setMemoryLimits(refusingFrom(limit.allocated() + 1));
        try host.feedBytes(accepted, front_buffer[0 .. prefix.len + half]);
        try std.testing.expect(limit.refusesNew());
        try host.feedBytes(accepted, hello.bytes()[half..]);
        try std.testing.expect(accepted.sessionOpen());
    }
    try expectEqual(0, limit.allocated());
}

test "a frame begun while a Host refused is started work once a piece is kept with room" {
    var limit = try pressure.Allocator.init(std.testing.allocator, roomy);
    {
        var host = limited(&limit, 0x91);
        defer host.deinit();
        var peer = unlimited(0x92);
        defer peer.deinit();
        const accepted = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7331", &.{});
        try peer.ensureAdvertisedLocator("tcp");
        const dialed = try peer.openDialedLocator(tcpLocator("127.0.0.1:7331"));
        defer peer.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        const prefix = stream_framing.renderPrefix(&prefix_buffer, hello.bytes().len);

        try host.setMemoryLimits(refusingFrom(limit.allocated()));
        try host.feedBytes(accepted, prefix);
        try host.feedBytes(accepted, hello.bytes()[0..1]);
        // The Host has room again, and keeping the rest of the frame is
        // what takes it to the soft limit.
        try host.setMemoryLimits(refusingFrom(limit.allocated() + 1));
        try std.testing.expect(!limit.refusesNew());
        try host.feedBytes(accepted, hello.bytes()[1..]);
        try std.testing.expect(limit.refusesNew());
        try std.testing.expect(accepted.sessionOpen());
    }
    try expectEqual(0, limit.allocated());
}

test "the least room between the limits holds a frame of the cap gathered from pieces" {
    var peak: Peak = .{ .child = std.testing.allocator };
    var limit = try pressure.Allocator.init(peak.allocator(), roomy);
    {
        var host = limited(&limit, 0x93);
        defer host.deinit();
        const accepted = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7341", &.{});
        const held = limit.allocated();
        // One byte under the soft limit, with the least room allowed above it.
        try host.setMemoryLimits(refusingFrom(held + 1));

        // The frame's content is not a message, so the session ends once it
        // is read. Reading it is what the room is for: memory never ran out.
        const body: [frame_cap]u8 = @splat(0);
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try host.feedBytes(accepted, stream_framing.renderPrefix(&prefix_buffer, body.len));
        try host.feedBytes(accepted, body[0 .. frame_cap - 1]);
        const before = peak.most;
        if (host.feedBytes(accepted, body[frame_cap - 1 ..])) |_| {} else |err| {
            try std.testing.expect(err != error.OutOfMemory);
        }
        // The gathered pieces and the frame's own block were held together,
        // which only a successful allocation of the block can show.
        try std.testing.expect(peak.most >= before + frame_cap);
        try std.testing.expect(peak.most <= held + 1 + band);
    }
    try expectEqual(0, limit.allocated());
}

test "an allocation past the hard limit fails its own work and the Host carries on" {
    var limit = try pressure.Allocator.init(std.testing.allocator, roomy);
    {
        var host = limited(&limit, 0x83);
        defer host.deinit();
        _ = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7311", &.{});
        const held = limit.allocated();

        // Sixty-four bytes of room is less than a session needs. The limit
        // is set directly, because the Host refuses a room this small.
        try limit.setLimits(.{ .soft = 1, .hard = held + 64, .limit = held + 64 });
        try expectError(error.OutOfMemory, publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7312", &.{}));
        try expectEqual(1, host.sessions.count());
        try expectEqual(held, limit.allocated());

        try host.setMemoryLimits(roomy);
        _ = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7312", &.{});
        try expectEqual(2, host.sessions.count());
    }
    try expectEqual(0, limit.allocated());
}

test "limits with too little room for a frame are refused" {
    const options = Host.Options.init(.unchecked, frame_cap);
    const m = 1 << 20;
    var narrow = try pressure.Allocator.init(std.testing.allocator, .{ .soft = m, .hard = m + band - 1, .limit = m + 2 * band });
    try expectError(error.InvalidMemoryLimit, Host.initLimited(&narrow, @splat(0x84), @splat(0x85), options));
    // Room for a release above the hard limit is held to the same least.
    var capped = try pressure.Allocator.init(std.testing.allocator, .{ .soft = m, .hard = m + band, .limit = m + 2 * band - 1 });
    try expectError(error.InvalidMemoryLimit, Host.initLimited(&capped, @splat(0x84), @splat(0x85), options));
    try expectError(error.InvalidMemoryLimit, Host.memoryLimitsUnder(2 * band, frame_cap));
    try expectEqual(refusingFrom(1), try Host.memoryLimitsUnder(2 * band + 1, frame_cap));

    var limit = try pressure.Allocator.init(std.testing.allocator, refusingFrom(m));
    var host = limited(&limit, 0x86);
    defer host.deinit();
    try expectError(error.InvalidMemoryLimit, host.setSessionLimits(frame_cap + 1, null, null, null, null));
    try host.setSessionLimits(frame_cap - 1, null, null, null, null);
    try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m, .limit = m + band }));
    try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m + frame_cap, .limit = m + frame_cap + band }));
    try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m + band, .limit = m + band }));
    const held = try limit.allocator().alloc(u8, 2 * band);
    defer limit.allocator().free(held);
    try expectError(error.MemoryLimitBelowUse, host.setMemoryLimits(.{ .soft = 1, .hard = band + 1, .limit = 2 * band - 1 }));
    // The least limit is the first one the Host takes.
    try expectError(error.MemoryLimitBelowUse, host.setMemoryLimit(host.leastMemoryLimit().? - 1));
    try host.setMemoryLimit(host.leastMemoryLimit().?);
    try host.setMemoryLimits(refusingFrom(m));
    try expectEqual(refusingFrom(m), limit.limitsNow().?);

    var plain = unlimited(0x87);
    defer plain.deinit();
    try expectError(error.MemoryNotCounted, plain.setMemoryLimits(roomy));
    try expectError(error.MemoryNotCounted, plain.setMemoryLimit(1 << 30));
}

test "a memory limit keeps room for the largest frame an open session may send" {
    var limit = try pressure.Allocator.init(std.testing.allocator, roomy);
    {
        var host = limited(&limit, 0x97);
        defer host.deinit();
        _ = try publishAndOpenAccepted(&host, "tcp", "127.0.0.1:7351", &.{});
        // The session keeps the cap it was made with.
        try host.setSessionLimits(frame_cap - 1, null, null, null, null);
        const m = limit.allocated() + 1;
        const lowered = Host.memoryBandFor(frame_cap - 1);
        try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m + lowered, .limit = m + 2 * lowered }));
        try host.setMemoryLimits(refusingFrom(m));
        // Limits made from one number keep that same room.
        try host.setMemoryLimit(m + 2 * band);
        try expectEqual(refusingFrom(m), limit.limitsNow().?);
        try expectError(error.InvalidMemoryLimit, host.setMemoryLimit(2 * band));
        try expectEqual(refusingFrom(m), limit.limitsNow().?);
        // No number removes the limit, and the Host still counts.
        try host.setMemoryLimit(null);
        try expectEqual(null, limit.limitsNow());
        try std.testing.expect(limit.allocated() != 0);
    }
    try expectEqual(0, limit.allocated());
}

/// Open one session pair and bring it to rest with the acceptor allowed
/// `hard` bytes. The limit is set directly, because the Host refuses limits
/// this close together, and that puts the hard limit in the way of the work.
fn openUnder(limit: *pressure.Allocator, hard: u64) !void {
    var host = limited(limit, 0x88);
    defer host.deinit();
    try limit.setLimits(.{ .soft = hard - 1, .hard = hard, .limit = hard });
    var peer = unlimited(0x89);
    defer peer.deinit();
    const pair = try harness.host_pair.openPair(&peer, &host, "127.0.0.1:7321");
    try pair.ah.releaseSession(pair.a);
    try pair.bh.releaseSession(pair.b);
}

test "a partner's release is served at the hard limit while its call is held" {
    const allocator = std.testing.allocator;
    var options = Host.Options.init(.unchecked, frame_cap);
    options.captp_version = .next;
    options.features = model.FeatureSet.full().forCaptpVersion(.next);
    var limit = try pressure.Allocator.init(allocator, roomy);
    {
        var client = test_host.init(allocator, @as([32]u8, @splat(0x94)), options);
        defer client.deinit();
        var server = try Host.initLimited(&limit, @splat(0x95), @splat(0x96), options);
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);
        const answers = &opened.pair.b.served.port.peer.session_state.inbound_answers;

        // One settled call leaves the client a release to send and the
        // server the answer row that release frees.
        const first = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        var captured = harness.CapturedString{};
        try client.vowOn(first, .{ .ctx = &captured, .func = harness.CapturedString.record });
        var rounds: usize = 0;
        while (captured.len == 0 and !captured.broken) : (rounds += 1) {
            if (rounds == 16) return error.CallDidNotSettle;
            _ = try harness.shuttleAll(&.{opened.pair});
            while (try client.nextAction()) |_| {}
            while (try server.nextAction()) |_| {}
        }
        const rows = answers.len();

        // The next call leaves behind the release. The server is given no
        // room at all for started work: its hard limit is what it holds.
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        var release = (try opened.pair.a.takeOutbound()) orelse return error.MissingFrame;
        defer release.deinit();
        var call = (try opened.pair.a.takeOutbound()) orelse return error.MissingFrame;
        defer call.deinit();
        const held = limit.allocated();
        try limit.setLimits(.{ .soft = held - 1, .hard = held, .limit = held + band });

        // The call is held with nothing recorded, in either feed form, even
        // with the release behind it, because a session's frames keep order.
        try expectError(error.OutOfMemory, server.feed(opened.pair.b, call.view()));
        var both: std.ArrayList(u8) = .empty;
        defer both.deinit(allocator);
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try both.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, call.bytes().len));
        try both.appendSlice(allocator, call.bytes());
        try both.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, release.bytes().len));
        try both.appendSlice(allocator, release.bytes());
        try expectError(error.OutOfMemory, server.feedBytes(opened.pair.b, both.items));
        try expectEqual(rows, answers.len());
        try expectEqual(held, limit.allocated());
        try std.testing.expect(opened.pair.b.sessionOpen());

        // At the hard limit a call arriving in pieces is not gathered: only
        // a front that says release is kept above it.
        const cut = call.bytes().len - 1;
        both.clearRetainingCapacity();
        try both.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, call.bytes().len));
        try both.appendSlice(allocator, call.bytes()[0..cut]);
        try expectError(error.OutOfMemory, server.feedBytes(opened.pair.b, both.items));
        try expectEqual(held, limit.allocated());

        // The release is served, which takes room above the hard limit, and
        // the server holds less for it. It arrives in three pieces, and the
        // room above the hard limit is what gathers them.
        const prefix = stream_framing.renderPrefix(&prefix_buffer, release.bytes().len);
        try server.feedBytes(opened.pair.b, prefix[0..1]);
        both.clearRetainingCapacity();
        try both.appendSlice(allocator, prefix[1..]);
        try both.appendSlice(allocator, release.bytes()[0 .. release.bytes().len - 1]);
        try server.feedBytes(opened.pair.b, both.items);
        try std.testing.expect(limit.allocated() > held);
        try expectEqual(rows, answers.len());
        try server.feedBytes(opened.pair.b, release.bytes()[release.bytes().len - 1 ..]);
        try expectEqual(rows - 1, answers.len());
        try std.testing.expect(limit.allocated() < held);

        // With room again, the same call is read.
        try server.setMemoryLimits(roomy);
        try server.feed(opened.pair.b, call.view());
        try expectEqual(rows, answers.len());
        while (try server.nextAction()) |_| {}
        while (try opened.pair.b.takeOutbound()) |taken| {
            var frame = taken;
            frame.deinit();
        }

        // A release and a call arrive together while the server refuses new
        // work. The release is served and the call stays with the server.
        // An embedder that resumes held input as it drains actions keeps
        // the session, and its drain ends.
        const settled = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        var again = harness.CapturedString{};
        try client.vowOn(settled, .{ .ctx = &again, .func = harness.CapturedString.record });
        rounds = 0;
        while (again.len == 0 and !again.broken) : (rounds += 1) {
            if (rounds == 16) return error.CallDidNotSettle;
            _ = try harness.shuttleAll(&.{opened.pair});
            while (try client.nextAction()) |_| {}
            while (try server.nextAction()) |_| {}
        }
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        both.clearRetainingCapacity();
        var frames: usize = 0;
        while (try opened.pair.a.takeOutbound()) |taken| : (frames += 1) {
            var frame = taken;
            defer frame.deinit();
            try both.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, frame.bytes().len));
            try both.appendSlice(allocator, frame.bytes());
        }
        try std.testing.expect(frames >= 2);
        const full = limit.allocated();
        try limit.setLimits(.{ .soft = 1, .hard = full, .limit = full + band });
        try server.feedBytes(opened.pair.b, both.items);
        try std.testing.expect(opened.pair.b.feed_tail.isActive());
        var drains: usize = 0;
        while (try server.nextAction()) |action| : (drains += 1) {
            try std.testing.expect(drains < 8);
            if (action == .flush) opened.pair.b.resumeAtDrain();
        }
        try std.testing.expect(opened.pair.b.sessionOpen());
        try std.testing.expect(opened.pair.b.feed_tail.isActive());
        try expectEqual(@as(usize, 0), opened.pair.b.served.queuedOutboundBytes());
        // The held call is a wait the Host measures, whoever resumes it.
        try expectEqual(.since, opened.pair.b.room.waited);
        try expectError(error.OutOfMemory, opened.pair.b.resumeFeed());
        try expectEqual(.since, opened.pair.b.room.waited);

        // Bytes that arrive behind the held call are refused before any of
        // them is copied, though started work has room for them.
        const kept = limit.allocated();
        try server.setMemoryLimits(.{ .soft = 1, .hard = kept + band, .limit = kept + 2 * band });
        try expectError(error.OutOfMemory, server.feedBytes(opened.pair.b, both.items));
        try expectEqual(kept, limit.allocated());

        // With room, a frame fed behind the held call is kept and the call
        // is read, though keeping the frame takes the server to its soft
        // limit.
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        var behind = (try opened.pair.a.takeOutbound()).?;
        defer behind.deinit();
        both.clearRetainingCapacity();
        try both.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, behind.bytes().len));
        try both.appendSlice(allocator, behind.bytes());
        try server.setMemoryLimits(refusingFrom(kept + 1));
        try server.feedBytes(opened.pair.b, both.items);
        try std.testing.expect(limit.refusesNew());
        try std.testing.expect(opened.pair.b.served.queuedOutboundBytes() != 0);

        // The first drain after the server has room resumes the call.
        try server.setMemoryLimits(roomy);
        while (try server.nextAction()) |action| {
            if (action == .flush) opened.pair.b.resumeAtDrain();
        }
        try std.testing.expect(!opened.pair.b.feed_tail.isActive());
        try std.testing.expect(opened.pair.b.served.queuedOutboundBytes() != 0);

        // A frame cut short behind a held call becomes the front of the
        // tail once the call is read. The server has room then, so the frame
        // is started work: it is read when whole, though its own bytes are
        // what keep the server at its soft limit.
        const third = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        var last = harness.CapturedString{};
        try client.vowOn(third, .{ .ctx = &last, .func = harness.CapturedString.record });
        rounds = 0;
        while (last.len == 0 and !last.broken) : (rounds += 1) {
            if (rounds == 16) return error.CallDidNotSettle;
            _ = try harness.shuttleAll(&.{opened.pair});
            while (try client.nextAction()) |_| {}
            while (try server.nextAction()) |_| {}
        }
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        _ = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        both.clearRetainingCapacity();
        frames = 0;
        var last_frame: usize = 0;
        while (try opened.pair.a.takeOutbound()) |taken| : (frames += 1) {
            var frame = taken;
            defer frame.deinit();
            last_frame = both.items.len;
            try both.appendSlice(allocator, stream_framing.renderPrefix(&prefix_buffer, frame.bytes().len));
            try both.appendSlice(allocator, frame.bytes());
        }
        try std.testing.expect(frames >= 3);
        const split = last_frame + (both.items.len - last_frame) / 2;
        const before = limit.allocated();
        try limit.setLimits(.{ .soft = 1, .hard = before + band, .limit = before + 2 * band });
        try server.feedBytes(opened.pair.b, both.items[0..split]);
        try std.testing.expect(opened.pair.b.feed_tail.isActive());
        drains = 0;
        while (try server.nextAction()) |action| : (drains += 1) {
            try std.testing.expect(drains < 8);
            if (action == .flush) opened.pair.b.resumeAtDrain();
        }
        try server.setMemoryLimits(roomy);
        while (try server.nextAction()) |action| {
            if (action == .flush) opened.pair.b.resumeAtDrain();
        }
        try expectEqual(split - last_frame, opened.pair.b.feed_tail.len);
        try server.setMemoryLimits(refusingFrom(limit.allocated()));
        try server.feedBytes(opened.pair.b, both.items[split..]);
        try std.testing.expect(!opened.pair.b.feed_tail.isActive());
    }
    try expectEqual(0, limit.allocated());
}

test "the answer to a Host's own call is read at its soft limit, and a held frame allocates nothing" {
    const allocator = std.testing.allocator;
    var options = Host.Options.init(.unchecked, frame_cap);
    options.captp_version = .next;
    options.features = model.FeatureSet.full().forCaptpVersion(.next);
    var peak: Peak = .{ .child = allocator };
    var limit = try pressure.Allocator.init(peak.allocator(), roomy);
    {
        var client = try Host.initLimited(&limit, @splat(0xa1), @splat(0xa2), options);
        defer client.deinit();
        var server = test_host.init(allocator, @as([32]u8, @splat(0xa3)), options);
        defer server.deinit();
        var dials: std.ArrayList(harness.ParkedDial) = .empty;
        defer dials.deinit(allocator);
        const opened = try openWidgetPair(allocator, &client, &server, &dials);

        // A second partner's hello waits for the client: a frame that starts
        // work.
        const waiting = try publishAndOpenAccepted(&client, "tcp", "127.0.0.1:7351", &.{});
        var other = unlimited(0xa4);
        defer other.deinit();
        try other.ensureAdvertisedLocator("tcp");
        const dialed = try other.openDialedLocator(tcpLocator("127.0.0.1:7351"));
        defer other.releaseSession(dialed) catch unreachable;
        var hello = (try dialed.takeOutbound()) orelse return error.MissingHello;
        defer hello.deinit();

        // The client calls, the server answers, and the answer is kept off
        // the wire until the client refuses new work.
        const call = try client.send(opened.pair.a, opened.widget, .{ .verb = "poke", .args = &.{} });
        var captured = harness.CapturedString{};
        try client.vowOn(call, .{ .ctx = &captured, .func = harness.CapturedString.record });
        while (try opened.pair.a.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            try server.feed(opened.pair.b, frame.view());
        }
        while (try server.nextAction()) |_| {}
        var answer = (try opened.pair.b.takeOutbound()) orelse return error.MissingFrame;
        defer answer.deinit();
        try std.testing.expect(captured.len == 0 and !captured.broken);

        const held = limit.allocated();
        try client.setMemoryLimits(refusingFrom(held));
        const allocations = peak.allocations;
        try expectError(error.OutOfMemory, client.feed(waiting, hello.view()));
        try expectEqual(allocations, peak.allocations);
        try std.testing.expect(!waiting.sessionOpen());

        // The answer arrives in pieces, all of them at the soft limit, and
        // is told from a frame that starts work once it is whole.
        var prefix_buffer: [stream_framing.prefix_buffer_bytes]u8 = undefined;
        try client.feedBytes(opened.pair.a, stream_framing.renderPrefix(&prefix_buffer, answer.bytes().len));
        try client.feedBytes(opened.pair.a, answer.bytes()[0 .. answer.bytes().len / 2]);
        try client.feedBytes(opened.pair.a, answer.bytes()[answer.bytes().len / 2 ..]);
        while (try client.nextAction()) |_| {}
        try std.testing.expect(captured.len != 0);
        try std.testing.expect(peak.most <= held + band);
        try client.setMemoryLimits(roomy);
    }
    try expectEqual(0, limit.allocated());
}

test "a Host under every hard limit from too small to roomy never passes it and never leaks" {
    var opened: usize = 0;
    var failed: usize = 0;
    var hard: u64 = 256;
    while (hard < 48 * frame_cap) : (hard += 256) {
        var peak: Peak = .{ .child = std.testing.allocator };
        var limit = try pressure.Allocator.init(peak.allocator(), roomy);
        if (openUnder(&limit, hard)) |_| {
            opened += 1;
        } else |err| switch (err) {
            // The call that ran out is refused, or the session whose frame
            // ran out has ended, which the pair's opening check reports.
            error.OutOfMemory, error.TestUnexpectedResult => failed += 1,
            else => return err,
        }
        try expectEqual(0, limit.allocated());
        try expectEqual(0, peak.live);
        try std.testing.expect(peak.most <= hard);
    }
    try std.testing.expect(opened > 8 and failed > 8);
}
