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

const band = Host.memoryBandFor(frame_cap);
const roomy = Host.memoryLimitsUnder(1 << 30, frame_cap) catch unreachable;

/// Limits that refuse new work from `soft` bytes, with the least room.
fn refusingFrom(soft: u64) pressure.Allocator.Limits {
    return .{ .soft = soft, .hard = soft + band, .limit = soft + 2 * band };
}

/// An allocator that records the most bytes it has had allocated at once,
/// counted apart from the limit under test.
const Peak = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    most: usize = 0,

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

test "a frame arriving in pieces at the soft limit is gathered and held whole" {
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
        // only once it is whole.
        const held = limit.allocated();
        try host.setMemoryLimits(refusingFrom(held));
        try host.feedBytes(accepted, prefix);
        try host.feedBytes(accepted, hello.bytes()[0..half]);
        try host.feedBytes(other, prefix);

        // The whole frame starts a session, so its last piece is refused
        // and stays with the caller.
        try expectError(error.OutOfMemory, host.feedBytes(accepted, hello.bytes()[half..]));
        try std.testing.expect(!accepted.sessionOpen());
        try host.setMemoryLimits(roomy);
        try host.feedBytes(accepted, hello.bytes()[half..]);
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
    try expectError(error.InvalidSessionLimit, host.setSessionLimits(frame_cap + 1, null, null, null, null));
    try host.setSessionLimits(frame_cap - 1, null, null, null, null);
    try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m, .limit = m + band }));
    try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m + frame_cap, .limit = m + frame_cap + band }));
    try expectError(error.InvalidMemoryLimit, host.setMemoryLimits(.{ .soft = m, .hard = m + band, .limit = m + band }));
    const held = try limit.allocator().alloc(u8, 2 * band);
    defer limit.allocator().free(held);
    try expectError(error.MemoryLimitBelowUse, host.setMemoryLimits(.{ .soft = 1, .hard = band + 1, .limit = 2 * band - 1 }));
    try expectEqual(band, limit.band());

    var plain = unlimited(0x87);
    defer plain.deinit();
    try expectError(error.InvalidMemoryLimit, plain.setMemoryLimits(roomy));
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

        // The release is served, which takes room above the hard limit, and
        // the server holds less for it.
        try server.feed(opened.pair.b, release.view());
        try expectEqual(rows - 1, answers.len());
        try std.testing.expect(limit.allocated() < held);

        // With room again, the same call is read.
        try server.setMemoryLimits(roomy);
        try server.feed(opened.pair.b, call.view());
        try expectEqual(rows, answers.len());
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
