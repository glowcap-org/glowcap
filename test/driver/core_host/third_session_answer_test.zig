//! A partner's pending answer, passed back as an argument, that the
//! application settles with a capability another session holds. The partner
//! gets a handoff give to redeem. The Host's own promise for the answer
//! settles to the capability itself, so what was queued on it is delivered.
const std = @import("std");
const glowcap = @import("glowcap");
const h = @import("harness.zig");
const support = @import("../../support/core_host.zig");
const fixture = @import("pending_fixture.zig");

const actors = glowcap.actors;
const core = glowcap.driver.core;
const model = glowcap.ocapn.model;
const Broken = glowcap.ocapn.engine.Broken;
const a = std.testing.allocator;

/// The third session's object: it counts the notes it is told and answers a
/// call with its name.
const Notes = struct {
    count: *usize,

    pub fn handle(self: *Notes, _: *actors.Turn, msg: actors.Delivery) !model.Argument {
        if (msg.is("name")) return .{ .string = "notes" };
        if (!msg.is("note")) return error.NoSuchMethod;
        self.count.* += 1;
        return .{ .void = {} };
    }
};

/// Keeps the one capability each call carries.
const Inbox = struct {
    kept: *std.ArrayList(core.Capability),

    pub fn handle(self: *Inbox, _: *core.HostTurn, _: ?[]const u8, args: core.Args) !core.Value {
        try self.kept.append(a, try args.capability(0));
        return .{ .void = {} };
    }
};

/// The names of the tells the Host could not deliver, in order.
const Undelivered = struct {
    observer: actors.ToldFailureObserver = .{ .func = hear },
    names: [4][64]u8 = undefined,
    details: [4][64]u8 = undefined,
    lens: [4][2]usize = undefined,
    count: usize = 0,

    fn hear(observer: *const actors.ToldFailureObserver, failure: actors.ToldFailure) void {
        const self: *Undelivered = @alignCast(@constCast(@fieldParentPtr("observer", observer)));
        const lost = switch (failure) {
            .undelivered => |lost| lost,
            .broke => unreachable,
        };
        const name = @errorName(lost.err);
        @memcpy(self.names[self.count][0..name.len], name);
        @memcpy(self.details[self.count][0..lost.detail.len], lost.detail);
        self.lens[self.count] = .{ name.len, lost.detail.len };
        self.count += 1;
    }

    fn expect(self: *const Undelivered, expected: []const [2][]const u8) !void {
        try std.testing.expectEqual(expected.len, self.count);
        for (expected, 0..) |record, i| {
            try std.testing.expectEqualStrings(record[0], self.names[i][0..self.lens[i][0]]);
            try std.testing.expectEqualStrings(record[1], self.details[i][0..self.lens[i][1]]);
        }
    }
};

/// The middle Host, between the asker whose answer is pending and the home of
/// the object that settles it.
const Fixture = struct {
    asker: core.Host,
    middle: core.Host,
    home: core.Host,
    asked: h.Pair,
    held: h.Pair,
    dials: std.ArrayList(h.ParkedDial),
    arena: std.heap.ArenaAllocator,
    kept: std.ArrayList(core.Capability),
    undelivered: Undelivered,
    resolver: u64,
    inbox: model.Reference,
    notes: core.Capability,
    count: usize,

    const answer: model.AnswerPosition = .from(64);

    fn init(f: *Fixture) !void {
        const options = core.Host.Options.init(.unchecked, h.frame_cap);
        f.dials = .empty;
        f.kept = .empty;
        f.resolver = 0;
        f.count = 0;
        f.undelivered = .{};
        f.arena = std.heap.ArenaAllocator.init(a);
        errdefer f.arena.deinit();
        f.asker = support.init(a, @splat(0xb1), options);
        errdefer f.asker.deinit();
        f.middle = support.init(a, @splat(0xb2), options);
        errdefer f.middle.deinit();
        f.home = support.init(a, @splat(0xb3), options);
        errdefer f.home.deinit();
        errdefer h.deinitParked(a, &f.dials);
        f.asked = try h.openPair(a, &f.asker, &f.middle, "127.0.0.1:7301", &f.dials);
        f.held = try h.openPair(a, &f.middle, &f.home, "127.0.0.1:7302", &f.dials);
        f.middle.vat.told_failure_observer = &f.undelivered.observer;
        _ = try f.held.b.served.publish(&f.home.vat, "notes", Notes, .{ .count = &f.count });
        _ = try f.asked.b.served.publish(&f.middle.vat, "later", core.Hosting(fixture.Holder), .{ .inner = .{ .resolver = &f.resolver } });
        _ = try f.asked.b.served.publish(&f.middle.vat, "inbox", core.Hosting(Inbox), .{ .inner = .{ .kept = &f.kept } });
        f.notes = try f.middle.liftCapability(f.held.a, try f.fetch(&f.middle, f.held.a, "notes"));
        const later = try f.asker.node.lowerForConn(f.asked.a.peer_handle, try f.fetch(&f.asker, f.asked.a, "later"));
        f.inbox = try f.asker.node.lowerForConn(f.asked.a.peer_handle, try f.fetch(&f.asker, f.asked.a, "inbox"));
        const peer = f.asked.a.served.port.peer;
        try peer.sendBorrowed(.{ .deliver = .{ .target = later, .args = &.{.{ .symbol = "ask" }}, .answer = answer } });
        try f.passAnswer();
        try std.testing.expect(f.resolver != 0);
    }

    fn deinit(f: *Fixture) void {
        for (f.kept.items) |held| f.middle.releaseCapabilityTerminal(held);
        f.kept.deinit(a);
        f.middle.releaseCapabilityTerminal(f.notes);
        f.arena.deinit();
        h.deinitParked(a, &f.dials);
        f.asker.deinit();
        f.middle.deinit();
        f.home.deinit();
    }

    fn fetch(f: *Fixture, host: *core.Host, session: *core.HostSession, name: []const u8) !model.Reference {
        var captured: h.CapturedRef = .{};
        try host.vowOn(try host.fetch(session, name), .{ .ctx = &captured, .func = h.CapturedRef.record });
        try f.pump();
        return captured.require();
    }

    /// The asker passes its own question to the middle Host as an argument.
    fn passAnswer(f: *Fixture) !void {
        const peer = f.asked.a.served.port.peer;
        try peer.sendBorrowed(.{ .deliver = .{ .target = f.inbox, .args = &.{
            .{ .symbol = "take" },
            .{ .reference = .{ .promise = .{ .answer_position = answer } } },
        } } });
        try peer.stepToIdle();
        try f.pump();
    }

    fn settle(f: *Fixture, value: core.Value) !void {
        try f.middle.resolverFulfillValue(f.resolver, value, f.arena.allocator());
        try f.pump();
    }

    fn pump(f: *Fixture) !void {
        try h.pumpToQuiescence(a, &.{ &f.asker, &f.middle, &f.home }, &.{ f.asked, f.held }, &f.dials);
    }
};

test "a promise for an answer settled with a third session's capability delivers its queue there" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const promise = f.kept.items[0];
    const arena = f.arena.allocator();
    try f.middle.tellValues(f.asked.b, promise, "note", &.{}, arena);
    var named: h.CapturedString = .{};
    const vow = try f.middle.sendValues(f.asked.b, promise, "name", &.{}, arena);
    try f.middle.vowOn(vow, .{ .ctx = &named, .func = h.CapturedString.record });

    try f.settle(.{ .capability = f.notes });
    try std.testing.expectEqual(@as(usize, 1), f.count);
    try std.testing.expectEqualStrings("notes", named.text());
    try std.testing.expect(!named.broken);
    const settled = try f.middle.settledCapability(promise);
    try std.testing.expectEqual(f.notes.raw(), settled.raw());

    // The same question passed again is the capability itself.
    try f.passAnswer();
    try std.testing.expectEqual(f.notes.raw(), f.kept.items[1].raw());
    try f.middle.tellValues(f.asked.b, f.kept.items[1], "note", &.{}, arena);
    try f.pump();
    try std.testing.expectEqual(@as(usize, 2), f.count);
    try f.undelivered.expect(&.{});
}

test "a tell queued on a promise that takes no message is reported by the name a direct tell gets" {
    const cases = [_]struct { reason: ?Broken, name: anyerror, detail: []const u8 }{
        .{ .reason = null, .name = error.UncallableTarget, .detail = "UncallableTarget" },
        .{ .reason = Broken.unnamed("no answer today"), .name = error.PromiseBroken, .detail = "no answer today" },
    };
    for (cases) |case| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const promise = f.kept.items[0];
        const arena = f.arena.allocator();
        try f.middle.tellValues(f.asked.b, promise, "note", &.{}, arena);
        try f.middle.tellApplicationValues(promise, "note", &.{}, arena);
        // A send's caller hears the break, so nothing is reported for it.
        var sent: h.CapturedString = .{};
        const vow = try f.middle.sendValues(f.asked.b, promise, "name", &.{}, arena);
        try f.middle.vowOn(vow, .{ .ctx = &sent, .func = h.CapturedString.record });
        if (case.reason) |reason| {
            try f.middle.resolverBreak(f.resolver, reason);
            try f.pump();
        } else try f.settle(.{ .string = "only data" });
        try std.testing.expect(sent.broken);
        const record = [2][]const u8{ @errorName(case.name), case.detail };
        try f.undelivered.expect(&.{ record, record });
        try std.testing.expectError(case.name, f.middle.tellValues(f.asked.b, promise, "note", &.{}, arena));
        try std.testing.expectEqual(@as(usize, 2), f.undelivered.count);
    }
}

const Shape = enum { list, record, tagged };

/// `caps` one level down in a value of `shape`, beside data.
fn nest(arena: std.mem.Allocator, shape: Shape, caps: [2]core.Capability) !core.Value {
    const first: core.Value = .{ .capability = caps[0] };
    const second: core.Value = .{ .capability = caps[1] };
    return switch (shape) {
        .list => .{ .list = try arena.dupe(core.Value, &.{ first, .{ .string = "data" }, second }) },
        .record => .{ .@"struct" = try arena.dupe(core.Value.StructEntry, &.{
            .{ .key = "a", .value = first },
            .{ .key = "b", .value = .{ .list = try arena.dupe(core.Value, &.{ .{ .integer = 7 }, second }) } },
        }) },
        .tagged => .{ .tagged = .{ .tag = "pair", .value = try arena.dupe(core.Value, &.{ first, second }) } },
    };
}

fn nested(shape: Shape, value: core.Value) [2]core.Capability {
    return switch (shape) {
        .list => .{ value.list[0].capability, value.list[2].capability },
        .record => .{ value.@"struct"[0].value.capability, value.@"struct"[1].value.list[1].capability },
        .tagged => .{ value.tagged.value[0].capability, value.tagged.value[1].capability },
    };
}

test "a promise for an answer settled with third session capabilities inside data holds those capabilities" {
    for (std.enums.values(Shape)) |shape| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var bells: usize = 0;
        _ = try f.held.b.served.publish(&f.home.vat, "bell", Notes, .{ .count = &bells });
        const bell = try f.middle.liftCapability(f.held.a, try f.fetch(&f.middle, f.held.a, "bell"));
        defer f.middle.releaseCapabilityTerminal(bell);
        const caps = [2]core.Capability{ f.notes, bell };
        const arena = f.arena.allocator();

        try f.settle(try nest(arena, shape, caps));
        // The same question passed again is read from the stored answer.
        try f.passAnswer();
        try std.testing.expectEqual(@as(usize, 2), f.kept.items.len);
        for (f.kept.items, 1..) |promise, told| {
            const row = f.middle.capability_promises.get(f.middle.capabilities.resolve(promise).?.deferred).?;
            const held = nested(shape, row.state.fulfilled_data.value);
            for (caps, held) |expected, actual| try std.testing.expectEqual(expected.raw(), actual.raw());
            for (held) |cap| try f.middle.tellApplicationValues(cap, "note", &.{}, arena);
            try f.pump();
            try std.testing.expectEqual(told, f.count);
            try std.testing.expectEqual(told, bells);
        }
        try f.undelivered.expect(&.{});

        // The retains leave with the promises and the partner's answer.
        for (f.kept.items) |promise| f.middle.releaseCapabilityTerminal(promise);
        f.kept.clearRetainingCapacity();
        const peer = f.asked.a.served.port.peer;
        try peer.sendBorrowed(.{ .gc_answer = .{ .positions = &.{Fixture.answer.int()} } });
        try peer.stepToIdle();
        try f.pump();
        // Actor boxes retire at an outermost Vat boundary.
        const boundary = try f.middle.vat.spawn(h.Widget, .{});
        defer f.middle.vat.releaseActor(boundary.local);
        _ = try f.middle.vat.near(boundary, .{ .verb = "poke", .args = &.{} });
        for (caps) |cap| try std.testing.expectEqual(@as(?u64, 1), f.middle.capabilities.retainCount(cap));
    }
}
