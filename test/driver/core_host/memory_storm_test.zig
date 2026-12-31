//! The whole protocol under a memory limit. One partner sends calls as fast
//! as it can, a quiet partner under its floor sends one at a time, and an
//! untrusted partner sends bytes that are no protocol at all. Every stream
//! arrives in pieces of any size. Whatever the limit, the Host never has
//! more than it allocated, ends no session that kept the protocol, runs each
//! session's calls in the order they were sent, and gives every byte back.

const std = @import("std");
const glowcap = @import("glowcap");
const test_host = @import("../../support/core_host.zig");
const harness = @import("harness.zig");
const fixture = @import("memory_limit_fixture.zig");
const sealed_pair = @import("../../support/sealed_pair.zig");

const driver = glowcap.driver;
const Host = driver.core.Host;
const HostSession = driver.core.HostSession;
const pressure = glowcap.foundation.pressure;
const stream_framing = glowcap.foundation.stream_framing;
const model = glowcap.ocapn.model;
const actors = glowcap.actors;

const floor_bytes = 16 * 1024;
const most_calls = 160;

fn options() Host.Options {
    var set = Host.Options.init(.unchecked, harness.frame_cap);
    set.memory_session_floor_bytes = floor_bytes;
    set.memory_patience_ms = std.math.maxInt(u32);
    return set;
}

/// The most bytes allocated at once, counted apart from the limit under test.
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

/// One caller's record of the answers it was given. The counter it calls
/// answers each call with how many it has run, so an answer out of place
/// shows a call that ran out of order.
const Answers = struct {
    sent: u64 = 0,
    answered: u64 = 0,
    out_of_order: bool = false,
    broken: bool = false,
    slots: [most_calls]Slot = undefined,

    const Slot = struct { answers: *Answers, expected: u64 };

    fn record(ctx: ?*anyopaque, resolution: actors.Resolution) void {
        const slot: *Slot = @ptrCast(@alignCast(ctx.?));
        const self = slot.answers;
        switch (resolution) {
            .fulfilled => |value| {
                if (value != .integer or value.integer != slot.expected) self.out_of_order = true;
                self.answered += 1;
            },
            .broken, .give => self.broken = true,
        }
    }
};

/// One direction of one stream, with the bytes its reader has not taken.
const Link = struct {
    from: *HostSession,
    to_host: *Host,
    to: *HostSession,
    pending: std.ArrayList(u8) = .empty,

    fn collect(self: *Link, allocator: std.mem.Allocator) !void {
        while (try self.from.takeOutbound()) |taken| {
            var frame = taken;
            defer frame.deinit();
            if (self.from.sealed == null) {
                var prefix: [stream_framing.prefix_buffer_bytes]u8 = undefined;
                try self.pending.appendSlice(allocator, stream_framing.renderPrefix(&prefix, frame.bytes().len));
            }
            try self.pending.appendSlice(allocator, frame.bytes());
        }
    }

    /// Feed a piece of any size. A reader that refuses it for memory took
    /// none of it, so it is offered again later.
    fn deliver(self: *Link, random: std.Random) !bool {
        var moved = false;
        if (self.to.sealed) |channel| if (channel.hasStagedInbound()) {
            const before = channel.staged.len;
            self.to.resumeFeed() catch |err| if (err != error.OutOfMemory and err != error.OutboundBackpressure) return err;
            moved = channel.staged.len != before;
        };
        if (self.pending.items.len == 0) return moved;
        const size = if (random.boolean()) self.pending.items.len else random.intRangeAtMost(usize, 1, self.pending.items.len);
        self.to_host.feedBytes(self.to, self.pending.items[0..size]) catch |err| switch (err) {
            // A reader short of memory, or one whose own output is not
            // taken yet, took none of it.
            error.OutOfMemory, error.OutboundBackpressure => return moved,
            else => return err,
        };
        @memmove(self.pending.items[0 .. self.pending.items.len - size], self.pending.items[size..]);
        self.pending.shrinkRetainingCapacity(self.pending.items.len - size);
        return true;
    }
};

const Caller = struct {
    host: *Host,
    session: *HostSession,
    counter: model.Reference,
    answers: Answers = .{},

    fn call(self: *Caller) !void {
        const slot = &self.answers.slots[@intCast(self.answers.sent)];
        self.answers.sent += 1;
        slot.* = .{ .answers = &self.answers, .expected = self.answers.sent };
        const vow = try self.host.send(self.session, self.counter, .{ .verb = "hit", .args = &.{} });
        try self.host.vowOn(vow, .{ .ctx = slot, .func = Answers.record });
    }

    fn settled(self: *const Caller) bool {
        return self.answers.answered == self.answers.sent;
    }
};

const Storm = struct {
    allocator: std.mem.Allocator,
    server: *Host,
    flood_host: *Host,
    quiet_host: *Host,
    links: [4]Link,
    dials: std.ArrayList(harness.ParkedDial) = .empty,
    now_ms: i64 = 1,

    fn round(self: *Storm, random: std.Random) !bool {
        var moved = false;
        for (&self.links) |*link| {
            try link.collect(self.allocator);
            if (try link.deliver(random)) moved = true;
        }
        // Each embedder resumes a session's held input when it has
        // flushed that session's output.
        for ([_]*Host{ self.flood_host, self.quiet_host, self.server }) |host| {
            while (try harness.popAction(host)) |action| {
                moved = true;
                if (action == .flush) if (host.sessionForPeer(action.flush)) |session| session.resumeAtDrain();
            }
        }
        self.now_ms += 50;
        _ = self.server.progressMemory(self.now_ms);
        for (&self.links) |*link| try link.collect(self.allocator);
        return moved;
    }

    fn quiesce(self: *Storm, random: std.Random) !void {
        var still: usize = 0;
        var rounds: usize = 0;
        while (still < 8) : (rounds += 1) {
            if (rounds == 4096) return error.StormDidNotQuiesce;
            still = if (try self.round(random)) 0 else still + 1;
        }
    }

    fn deinit(self: *Storm) void {
        for (&self.links) |*link| link.pending.deinit(self.allocator);
        harness.deinitParked(self.allocator, &self.dials);
    }
};

/// Fetch the counter `accepted` publishes over an open pair.
fn fetchCounter(run: *Storm, host: *Host, dialed: *HostSession, accepted: *HostSession, hits: *usize, random: std.Random) !model.Reference {
    _ = try accepted.served.publish(&accepted.host.vat, "counter", harness.FairCounter, .{ .hits = hits });
    var fetched = harness.CapturedRef{};
    try host.vowOn(try host.fetch(dialed, "counter"), .{ .ctx = &fetched, .func = harness.CapturedRef.record });
    try run.quiesce(random);
    return fetched.require();
}

fn storm(seed: u64, sealed: bool, extra: u64, peak: *Peak, limit: *pressure.Allocator) !usize {
    const allocator = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    const flood_seed: [32]u8 = @splat(0xe1);
    const server_seed: [32]u8 = @splat(0xe2);
    const quiet_seed: [32]u8 = @splat(0xe4);

    var flood_host = if (sealed) sealed_pair.sealedHost(allocator, flood_seed, 0xe5, options()) else test_host.init(allocator, flood_seed, options());
    defer flood_host.deinit();
    var quiet_host = if (sealed) sealed_pair.sealedHost(allocator, quiet_seed, 0xe6, options()) else test_host.init(allocator, quiet_seed, options());
    defer quiet_host.deinit();
    var server = try Host.initLimited(limit, server_seed, @splat(0xe3), options());
    defer server.deinit();

    var dials: std.ArrayList(harness.ParkedDial) = .empty;
    const Ends = struct { a: *HostSession, b: *HostSession };
    const flood: Ends, const quiet: Ends = if (sealed) pairs: {
        const first = try sealed_pair.openSealedPair(allocator, &flood_host, flood_seed, &server, server_seed, null, null);
        const second = try sealed_pair.openSealedPair(allocator, &quiet_host, quiet_seed, &server, server_seed, null, null);
        break :pairs .{ .{ .a = first.a, .b = first.b }, .{ .a = second.a, .b = second.b } };
    } else pairs: {
        const first = try harness.openPair(allocator, &flood_host, &server, "127.0.0.1:7401", &dials);
        const second = try harness.openPair(allocator, &quiet_host, &server, "127.0.0.1:7402", &dials);
        break :pairs .{ .{ .a = first.a, .b = first.b }, .{ .a = second.a, .b = second.b } };
    };

    var run: Storm = .{
        .allocator = allocator,
        .server = &server,
        .flood_host = &flood_host,
        .quiet_host = &quiet_host,
        .dials = dials,
        .links = .{
            .{ .from = flood.a, .to_host = &server, .to = flood.b },
            .{ .from = flood.b, .to_host = &flood_host, .to = flood.a },
            .{ .from = quiet.a, .to_host = &server, .to = quiet.b },
            .{ .from = quiet.b, .to_host = &quiet_host, .to = quiet.a },
        },
    };
    defer run.deinit();

    var flood_hits: usize = 0;
    var quiet_hits: usize = 0;
    var flooder: Caller = .{ .host = &flood_host, .session = flood.a, .counter = undefined };
    var quieter: Caller = .{ .host = &quiet_host, .session = quiet.a, .counter = undefined };
    flooder.counter = try fetchCounter(&run, &flood_host, flood.a, flood.b, &flood_hits, random);
    quieter.counter = try fetchCounter(&run, &quiet_host, quiet.a, quiet.b, &quiet_hits, random);

    // An untrusted partner, on a stream of its own, sends no protocol.
    const untrusted = try harness.publishAndOpenAccepted(&server, "tcp", "127.0.0.1:7403", &.{});
    var refused: usize = 0;

    try server.setMemoryLimits(fixture.refusingFrom(limit.allocated() + extra));
    const limits = server.memory.?.limitsNow().?;
    peak.most = peak.live;

    var served_under_pressure: usize = 0;
    var step: usize = 0;
    while (step < 400) : (step += 1) {
        switch (random.uintLessThan(u8, 8)) {
            0...3 => if (flooder.answers.sent < most_calls) for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
                if (flooder.answers.sent == most_calls) break;
                flooder.call() catch |err| switch (err) {
                    error.OutboundBackpressure => {
                        flooder.answers.sent -= 1;
                        break;
                    },
                    else => return err,
                };
            },
            4 => if (quieter.settled() and quieter.answers.sent < most_calls) try quieter.call(),
            5 => {
                var junk: [96]u8 = undefined;
                random.bytes(&junk);
                if (server.feedBytes(untrusted, junk[0..random.intRangeAtMost(usize, 1, junk.len)])) |_| {} else |_| refused += 1;
            },
            else => {},
        }
        const before = quieter.answers.answered;
        _ = try run.round(random);
        if (server.memory.?.refusesNew()) served_under_pressure += quieter.answers.answered - before;
        try std.testing.expect(peak.most <= limits.limit);
    }

    // With room again, everything sent is answered, in the order sent.
    try server.setMemoryLimits(fixture.roomy);
    try run.quiesce(random);
    try std.testing.expect(flood.b.sessionOpen() and quiet.b.sessionOpen());
    try std.testing.expect(flood.a.sessionOpen() and quiet.a.sessionOpen());
    for ([_]*const Caller{ &flooder, &quieter }) |caller| {
        try std.testing.expect(caller.settled());
        try std.testing.expect(!caller.answers.out_of_order and !caller.answers.broken);
    }
    try std.testing.expectEqual(flooder.answers.sent, flood_hits);
    try std.testing.expectEqual(quieter.answers.sent, quiet_hits);
    return served_under_pressure;
}

fn storms(sealed: bool) !void {
    var served_under_pressure: usize = 0;
    var seed: u64 = 1;
    while (seed <= 24) : (seed += 1) {
        const extra: u64 = switch (seed % 6) {
            0 => 0,
            1 => 512,
            2 => 2 * 1024,
            3 => 8 * 1024,
            4 => 32 * 1024,
            else => 128 * 1024,
        };
        var peak: Peak = .{ .child = std.testing.allocator };
        var limit = try pressure.Allocator.init(peak.allocator(), fixture.roomy);
        served_under_pressure += storm(seed, sealed, extra, &peak, &limit) catch |err| {
            std.debug.print("\nstorm seed {d} sealed {} extra {d}: {s}\n", .{ seed, sealed, extra, @errorName(err) });
            return err;
        };
        try std.testing.expectEqual(0, limit.allocated());
        try std.testing.expectEqual(0, peak.live);
    }
    // A quiet partner under its floor was served while the Host refused.
    try std.testing.expect(served_under_pressure != 0);
}

test "under any memory limit a Host keeps its limit, its sessions and their order" {
    try storms(false);
}

test "under any memory limit a Host keeps its limit, its sealed sessions and their order" {
    try storms(true);
}
