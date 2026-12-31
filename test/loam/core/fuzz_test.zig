//! Schedule, held-back room and receipt laws over in-memory histories.
//! The seeds caught a missing backoff and a charge applied to the
//! wrong outcome. Physical write costs and reopening
//! an engine remain backend checks.
const std = @import("std");
const f = @import("fixture.zig");
const core = f.core;
const size = core.size;
const history = @import("schedule_history.zig");
const corpus = @import("../../support/corpus_seeds.zig");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

const regression_seeds = [_][]const u8{};

test "fuzz: pressure collection schedules and charges survive receipt changes" {
    const cases = [_][]const u8{
        corpus.seed(&.{ 3, 0, 2, 5, 5, 5, 5, 0, 3, 4, 0, 6, 2, 7, 0 }),
        corpus.seed(&.{ 255, 4, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }),
        corpus.seed(&.{ 0, 255, 0, 0, 0, 0, 5, 6, 4, 5, 3, 2, 1 }),
    };
    try std.testing.fuzz({}, run, .{ .corpus = (cases ++ regression_seeds)[0..] });
}

fn run(_: void, smith: *std.testing.Smith) anyerror!void {
    var storage: [128]u8 = undefined;
    const input = storage[0..smith.slice(&storage)];
    if (input.len < 3) return;
    const work = @as(usize, input[0]) + 1;
    var model: history.Model = .{ .plan = undefined };
    model.plan = try .init(8, 1 + @as(u64, input[1]), work, model.now);
    const events = std.enums.values(history.Event);
    for (input[2..]) |byte| _ = try model.apply(events[byte % events.len]);
    try backoff(work, input[2..]);
    try deletes(4 * work, input[2..]);
    try receipt(input[0], input[1], input[2]);
    try f.checkShrinkingDisk(.{ .soft = 1024, .hard = 1280, .removal = 1536, .limit = 1792 }, input[0], input[1], input[2]);
}

// Count the wait in orphan events, independently of the schedule's
// exponent. Finish a cycle on either side of the doubling threshold.
fn backoff(work: usize, steps: []const u8) !void {
    var now: core.Schedule.Facts = .{ .revision = 1, .record_bytes = 0, .refused_for_room = 0, .could_orphan = 0, .near_full = true, .running = false, .traces = true };
    var plan = core.Schedule.forRoom(work, now);
    var wait: u64 = 1;
    for (steps) |byte| {
        try expect(plan.due(now));
        plan.began(now, plan.nextStep(now));
        now.revision += 1;
        now.reclaimed = byte >> 7;
        plan.finishedStep(now);
        wait = if (now.reclaimed != 0) 1 else @min(wait * 2, 1 << core.Schedule.most_fruitless);
        now.could_orphan += wait - 1;
        try expect(!plan.due(now));
        if (byte & 64 != 0) {
            now.refused_for_room += 1;
            try equal(wait > 1, plan.due(now));
        }
        now.could_orphan += 1;
    }
    try expect(plan.due(now));
}

fn deletes(reserve: u64, steps: []const u8) !void {
    const share = reserve / size.Account.held_back_share;
    const baseline = reserve * 32;
    const wall = baseline + reserve;
    var account = try size.Account.init(.under(baseline));
    account.observe(baseline);
    try account.follow(.under(baseline), wall);
    var deferred: u64 = 0;
    for (steps) |byte| {
        const before = account.used();
        const growth = if (byte & 1 == 0) share else byte % (share + 1);
        try expectError(error.StorageCapacity, account.admit(.shrinks, before + share + 1));
        try equal(before, account.used());
        try account.admit(.shrinks, before + growth);
        try expect(account.used() <= wall);
        // The previous batch's pages become usable only after this write.
        account.observe(before + growth - deferred);
        deferred = growth;
    }
}

fn receipt(a: u8, b: u8, c: u8) !void {
    const revision: u64 = if (a == 255) std.math.maxInt(u64) else a;
    const ticket: core.Ticket = .{ .store = f.id, .incarnation = b, .sequence = 1 + @as(u64, c), .revision = revision };
    const batch: core.Batch = .{ .ticket = ticket, .changes = &.{}, .limits = f.limits.records, .schemas = &f.schemas };
    var stamp: core.Metadata = .{ .store = f.id, .incarnation = b, .revision = revision, .last_sequence = ticket.sequence - 1 };
    var account = try size.Account.init(.under(1024));
    account.observe(896);
    const loan = 1 + @as(u64, b % 32);
    try account.admit(.collects, 896 + loan);
    const before = account.standing();
    const next = try account.prepare(ticket, .collects, before.used + 1, true);
    try equal(next, account.proposed());
    var other = ticket;
    other.sequence += 1;
    try expectError(error.StaleCompletion, account.checkTicket(other));
    try account.checkTicket(ticket);
    const committed = c & 1 != 0 and revision != std.math.maxInt(u64);
    try expect((try batch.resolve(.{ .metadata = stamp })) == .unchanged);
    stamp.last_sequence = ticket.sequence;
    try expectError(error.RecoveryRequired, batch.resolve(.{ .metadata = stamp }));
    stamp.incarnation += 1;
    try expectError(error.StaleWriter, batch.resolve(.{ .metadata = stamp }));
    stamp.incarnation -= 1;
    try equal(before, account.standing());
    try equal(loan, account.limiter.collecting);
    if (committed) stamp.revision += 1 else stamp.last_sequence -= 1;
    const resolved = try batch.resolve(.{ .metadata = stamp });
    try equal(committed, resolved == .committed);
    account.settle(resolved == .committed);
    try equal(if (committed) next else before, account.standing());
    try equal(if (committed) 0 else loan, account.limiter.collecting);
}
