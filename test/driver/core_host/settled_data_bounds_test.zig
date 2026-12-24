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

test "a chain limit of the largest count still bounds the search for a cycle" {
    var f: Fixture = undefined;
    try f.init(0xC5, "127.0.0.1:9939");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    f.host.opts.limits.max_resolution_chain = std.math.maxInt(usize);
    const questions = try Questions.ask(&f, arena, 1);
    try questions.answer(0, .{ .list = questions.promises });
    try std.testing.expectEqualStrings(engine.resolution_chain.cycle_message, rowOf(&f, questions.promises[0]).state.broken.message());
    try questions.release(0);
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

test "a settled answer too deep where it is named costs a lift each read it fails" {
    var f: Fixture = undefined;
    try f.init(0xD2, "127.0.0.1:9938");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The answer holds one leaf, then lists as deep as a value may nest. Named
    // inside one more list, its last list is one level too deep, after
    // everything before it was copied.
    const questions = try Questions.ask(&f, arena, 1);
    const leaf: [1024]u8 = @splat('x');
    var deep: driver.Value = .{ .void = {} };
    for (1..model.max_value_depth) |_| {
        const items = try arena.dupe(driver.Value, &.{deep});
        deep = .{ .list = items };
    }
    try questions.answer(0, .{ .list = &.{ .{ .bytes = &leaf }, deep } });
    try questions.release(0);
    const elements = model.max_value_depth + 2;

    const mentions = try arena.alloc(model.Argument, 32);
    @memset(mentions, Questions.reference(0));
    const limits = &f.host.opts.limits;
    const bounds = [_]struct { max_frame_bytes: usize, max_lifted_answer_bytes: u32, reads: usize }{
        .{ .max_frame_bytes = 4 * elements, .max_lifted_answer_bytes = 1 << 24, .reads = 4 },
        .{ .max_frame_bytes = 1 << 20, .max_lifted_answer_bytes = 3 * leaf.len, .reads = 3 },
    };
    for (bounds) |bound| {
        limits.max_frame_bytes = bound.max_frame_bytes;
        limits.max_lifted_answer_bytes = bound.max_lifted_answer_bytes;
        const lifted = try f.lift(arena, &.{.{ .list = mentions }}, .borrowed);
        for (lifted[0].list, 0..) |value, index| {
            const expected: anyerror = if (index < bound.reads) error.ValueTooDeep else error.ValueTooLarge;
            try std.testing.expectEqualStrings(@errorName(expected), rowOf(&f, value).state.broken.message());
            try f.host.releaseCapability(value.capability, 1);
        }
        try std.testing.expectEqual(0, f.state().inbound_answers.host_data_bytes);
        try std.testing.expectEqual(0, f.host.capability_promises.count());
    }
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

test "one settled byte string named many times is refused before a send copies it" {
    var f: Fixture = undefined;
    try f.init(0xD0, "127.0.0.1:9937");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state = f.state();

    // The first question settles to one long byte string, held and charged
    // once. The second stays open to be answered with it, and the third is a
    // promise a send can queue on.
    const questions = try Questions.ask(&f, arena, 3);
    const leaf_bytes = 256 * 1024;
    const leaf = try arena.alloc(u8, leaf_bytes);
    @memset(leaf, 'x');
    try questions.answer(0, .{ .bytes = leaf });
    try std.testing.expectEqualStrings(leaf, rowOf(&f, questions.promises[0]).state.fulfilled_data.value.bytes);
    const held = state.inbound_answers.host_data_bytes;
    try std.testing.expect(held >= leaf_bytes and held < 2 * leaf_bytes);

    const fits = f.host.opts.outboundHighWaterBytes() / leaf_bytes;
    try std.testing.expect(fits > 1);
    const mentions = try arena.alloc(driver.Value, 8 * fits);
    @memset(mentions, questions.promises[0]);

    // The read that spends the room completes, and the next is refused.
    var prepared = try f.host.prepareValues(f.session, arena, mentions[0..fits]);
    prepared.deinit();
    try std.testing.expectError(error.ValueTooLarge, f.host.prepareValues(f.session, arena, mentions[0 .. fits + 1]));

    // A reply and a queued send are each refused with nothing kept.
    const live = f.host.capabilities.liveCount();
    const reply: driver.Value = .{ .list = mentions };
    try std.testing.expectError(error.ValueTooLarge, f.host.resolverFulfillValue(Parked.resolvers[1], reply, arena));
    try std.testing.expectError(error.ValueTooLarge, f.host.sendValues(f.session, questions.promises[2].capability, "take", &.{reply}, arena));
    try std.testing.expectEqual(live, f.host.capabilities.liveCount());
    try std.testing.expectEqual(held, state.inbound_answers.host_data_bytes);
    try std.testing.expect(!f.peer().hasOutbound());

    // A lift owns and charges a copy for each mention, so the session's own
    // byte bound holds it and the send's does not.
    const named = try arena.alloc(model.Argument, fits + 1);
    @memset(named, Questions.reference(0));
    const lifted = try f.lift(arena, named, .borrowed);
    for (lifted) |value| {
        try std.testing.expectEqual(leaf_bytes, rowOf(&f, value).state.fulfilled_data.value.bytes.len);
        try f.host.releaseCapability(value.capability, 1);
    }

    // The refused reply left its question open, so it can still be answered.
    try questions.answer(1, .{ .void = {} });
    try questions.answer(2, .{ .void = {} });
    try questions.release(0);
    try std.testing.expectEqual(0, state.inbound_answers.host_data_bytes);
    try std.testing.expectEqual(0, f.host.capability_promises.count());
}

test "answers nested in one another charge the lifted answer bytes together" {
    var f: Fixture = undefined;
    try f.init(0xCE, "127.0.0.1:9936");
    defer f.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state = f.state();

    const questions = try Questions.ask(&f, arena, 4);
    try questions.answerEachWithTheNext(1);
    try questions.release(0);
    try std.testing.expectEqual(0, state.inbound_answers.host_data_bytes);

    // One lift copies every answer in the chain, and holds a charge for each.
    const lifted = try f.lift(arena, &.{Questions.reference(0)}, .borrowed);
    const chain_bytes = state.inbound_answers.host_data_bytes;
    const outer_bytes = rowOf(&f, lifted[0]).state.fulfilled_data.charge;
    try std.testing.expect(outer_bytes > 0 and outer_bytes < chain_bytes);
    try f.host.releaseCapability(lifted[0].capability, 1);
    try std.testing.expectEqual(0, state.inbound_answers.host_data_bytes);

    // A bound that fits every answer alone and one byte less than the chain
    // refuses the lift, and the copies already made return their charges.
    state.limits.max_lifted_answer_bytes = chain_bytes - 1;
    try std.testing.expectError(error.LiftedAnswerBytesExceeded, f.lift(arena, &.{Questions.reference(0)}, .borrowed));
    try std.testing.expectEqual(0, state.inbound_answers.host_data_bytes);
    try std.testing.expectEqual(0, f.host.capability_promises.count());

    state.limits.max_lifted_answer_bytes = chain_bytes;
    const fits = try f.lift(arena, &.{Questions.reference(0)}, .borrowed);
    try std.testing.expectEqual(chain_bytes, state.inbound_answers.host_data_bytes);
    try f.host.releaseCapability(fits[0].capability, 1);
    try std.testing.expectEqual(0, state.inbound_answers.host_data_bytes);
}
