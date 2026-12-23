//! A promise that settled to data is that data wherever a value holds it, and
//! answers can hold one another's promises. These tests build such answers
//! from a partner's open questions and check that what they stand for stays a
//! value: no promise holds itself, and no lift or lowering reads deeper or
//! further than a value may be.

const std = @import("std");
const glowcap = @import("glowcap");
const host_pair = @import("../../support/host_pair.zig");
const fixture = @import("borrowed_lift_fixture.zig");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const driver = glowcap.driver;
const Row = @FieldType(@FieldType(driver.core.Host, "capability_promises").KV, "value");
const allocator = std.testing.allocator;
const Fixture = fixture.Fixture;

/// Parks every answer and keeps each resolver in the order the calls arrived.
const Parked = struct {
    var resolvers: [max_questions]u64 = undefined;
    var count: usize = 0;
    pub fn handle(_: *@This(), turn: *driver.HostTurn, _: ?[]const u8, _: driver.Args) !driver.Value {
        resolvers[count] = try turn.deferAnswer();
        count += 1;
        return .{ .void = {} };
    }
};

const max_questions = model.max_value_depth + 8;
const first_answer = 100;

/// The partner's open questions, each lifted as the promise the Host holds.
const Questions = struct {
    f: *Fixture,
    arena: std.mem.Allocator,
    promises: []const driver.Value,

    fn ask(f: *Fixture, arena: std.mem.Allocator, count: usize) !Questions {
        Parked.count = 0;
        _ = try f.session.served.publish(&f.host.vat, "parked", driver.core.Hosting(Parked), .{ .inner = .{} });
        const parked = try fixture.partnerImport(f, "parked");
        const promises = try arena.alloc(driver.Value, count);
        for (promises, 0..) |*promise, index| {
            try f.pair.b.served.port.peer.sendBorrowed(.{ .deliver = .{
                .target = .{ .far = model.FarRef.object(parked) },
                .args = &.{.{ .symbol = "park" }},
                .answer = .from(first_answer + index),
            } });
            try f.pair.b.served.port.peer.stepToIdle();
            try host_pair.shuttleUntilQuiet(&.{f.pair});
            promise.* = (try f.lift(arena, &.{reference(index)}, .borrowed))[0];
        }
        try std.testing.expectEqual(count, Parked.count);
        return .{ .f = f, .arena = arena, .promises = promises };
    }

    fn reference(index: usize) model.Argument {
        return .{ .reference = .{ .promise = .{ .answer_position = .from(first_answer + index) } } };
    }

    /// Answer question `index` with `value` and let the promise settle.
    fn answer(self: Questions, index: usize, value: driver.Value) !void {
        try self.f.host.resolverFulfillValue(Parked.resolvers[index], value, self.arena);
        try host_pair.pumpToQuiescence(&.{self.f.pair});
    }

    /// Answer each question but the last with `width` mentions of the next
    /// one's promise, first to last, so each answer is stored while the promise
    /// inside it is still pending.
    fn answerEachWithTheNext(self: Questions, width: usize) !void {
        for (self.promises[0 .. self.promises.len - 1], 0..) |_, index| {
            const items = try self.arena.alloc(driver.Value, width);
            @memset(items, self.promises[index + 1]);
            try self.answer(index, .{ .list = items });
        }
        try self.answer(self.promises.len - 1, .{ .list = &.{} });
    }

    fn release(self: Questions, from: usize) !void {
        for (self.promises[from..]) |promise| try self.f.host.releaseCapability(promise.capability, 1);
        try host_pair.pumpToQuiescence(&.{self.f.pair});
    }
};

fn rowOf(f: *Fixture, value: driver.Value) *Row {
    return f.host.capability_promises.getPtr(f.host.capabilities.resolve(value.capability).?.deferred).?;
}

test "an answer whose data holds its own promise breaks the promise instead of holding itself" {
    var f: Fixture = undefined;
    try f.init(0xC4, "127.0.0.1:9931");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const questions = try Questions.ask(&f, arena, 1);
    try questions.answer(0, .{ .list = questions.promises });
    try std.testing.expectEqualStrings(engine.resolution_chain.cycle_message, rowOf(&f, questions.promises[0]).state.broken.message());

    // The broken row holds nothing, so the application's release retires it.
    try questions.release(0);
    try std.testing.expectEqual(0, f.host.capability_promises.count());

    // The stored answer still names the promise, which now reads as broken.
    const again = try f.lift(arena, &.{Questions.reference(0)}, .borrowed);
    const inner = rowOf(&f, again[0]).state.fulfilled_data.value.list[0];
    try std.testing.expect(std.mem.endsWith(u8, rowOf(&f, inner).state.broken.message(), engine.resolution_chain.cycle_message));
    try f.host.releaseCapability(again[0].capability, 1);
    try std.testing.expectEqual(0, f.host.capability_promises.count());
}

test "two answers that hold each other's promises leave no row behind" {
    var f: Fixture = undefined;
    try f.init(0xC6, "127.0.0.1:9932");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const questions = try Questions.ask(&f, arena, 2);
    try questions.answer(0, .{ .list = questions.promises[1..2] });
    try questions.answer(1, .{ .list = questions.promises[0..1] });
    try std.testing.expectEqualStrings(engine.resolution_chain.cycle_message, rowOf(&f, questions.promises[1]).state.broken.message());
    try questions.release(0);
    try std.testing.expectEqual(0, f.host.capability_promises.count());
}

test "answers nested through their promises lift no deeper than a value may be" {
    var f: Fixture = undefined;
    try f.init(0xC8, "127.0.0.1:9933");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const questions = try Questions.ask(&f, arena, max_questions);
    try questions.answerEachWithTheNext(1);
    try questions.release(0);
    try std.testing.expectEqual(0, f.host.capability_promises.count());

    // Each stored answer is one list around the next answer's promise. The
    // lift follows them as one value and breaks the promise that would sit
    // past the deepest container.
    const lifted = try f.lift(arena, &.{Questions.reference(0)}, .borrowed);
    var row = rowOf(&f, lifted[0]);
    var depth: usize = 0;
    while (row.state == .fulfilled_data) : (depth += 1) row = rowOf(&f, row.state.fulfilled_data.value.list[0]);
    try std.testing.expectEqual(model.max_value_depth, depth);
    try std.testing.expectEqualStrings(@errorName(error.ValueTooDeep), row.state.broken.message());
    try f.host.releaseCapability(lifted[0].capability, 1);
    try std.testing.expectEqual(0, f.host.capability_promises.count());
}

/// Answers that each mention the next one's promise twice stand for a value
/// that doubles at every level.
const doubling_levels = 18;
const room_elements = 256;

test "answers that share one another's promises lift within the room of one value" {
    var f: Fixture = undefined;
    try f.init(0xCA, "127.0.0.1:9934");
    defer f.deinit();
    f.host.opts.limits.max_frame_bytes = room_elements;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const questions = try Questions.ask(&f, arena, doubling_levels);
    try questions.answerEachWithTheNext(2);
    try questions.release(0);
    try std.testing.expectEqual(0, f.host.capability_promises.count());

    // Every answer read costs the room at least one element, and the read
    // that spends the room is the last one.
    const lifted = try f.lift(arena, &.{Questions.reference(0)}, .borrowed);
    try std.testing.expect(f.host.capability_promises.count() <= 2 * room_elements);
    var row = rowOf(&f, lifted[0]);
    while (row.state == .fulfilled_data) row = rowOf(&f, row.state.fulfilled_data.value.list[1]);
    try std.testing.expectEqualStrings(@errorName(error.ValueTooLarge), row.state.broken.message());
    try f.host.releaseCapability(lifted[0].capability, 1);
    try std.testing.expectEqual(0, f.host.capability_promises.count());
}

test "settled promises that share one another lower within the room of one value" {
    var f: Fixture = undefined;
    try f.init(0xCC, "127.0.0.1:9935");
    defer f.deinit();
    f.host.opts.limits.max_frame_bytes = room_elements;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The first promise stays held, and each row's data holds the next row.
    const questions = try Questions.ask(&f, arena, doubling_levels);
    try questions.answerEachWithTheNext(2);
    try questions.release(1);
    try std.testing.expectEqual(doubling_levels, f.host.capability_promises.count());

    const live = f.host.capabilities.liveCount();
    try std.testing.expectError(error.ValueTooLarge, f.host.prepareValues(f.session, arena, questions.promises[0..1]));
    try std.testing.expectEqual(live, f.host.capabilities.liveCount());

    try f.host.releaseCapability(questions.promises[0].capability, 1);
    try std.testing.expectEqual(0, f.host.capability_promises.count());
}
