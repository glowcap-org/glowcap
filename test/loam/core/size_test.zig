//! A store's size account gives each kind of batch its own ceiling, counts nothing for a refusal, and follows the engine's measure.
const std = @import("std");
const size = @import("fixture.zig").core.size;

const limits: size.Limits = .{ .soft = 100, .hard = 120, .removal = 140, .limit = 160 };
/// A declared removal stops halfway between `hard` and `removal`.
const declared = 130;
const collection_room = limits.limit - limits.removal;

fn holding(bytes: u64) !size.Account {
    var account = try size.Account.init(limits);
    account.observe(bytes);
    return account;
}

test "a store is near full from one batch's room below its soft limit" {
    for (0..limits.limit) |kept| {
        const account = try holding(kept);
        try std.testing.expectEqual(kept >= limits.soft - (limits.hard - limits.soft), account.standing().nearFull());
    }
}

test "every kind of batch is admitted up to its own ceiling and a refusal counts nothing" {
    for (0..limits.removal + 1) |kept| {
        for (0..48) |growth| {
            for (std.enums.values(size.Kind)) |kind| {
                var account = try holding(kept);
                const after = kept + growth;
                const allowed = switch (kind) {
                    .adds => kept < limits.soft and after <= limits.hard,
                    .removes => growth == 0 or after <= declared,
                    // A store that opens over its hard limit has its room
                    // to delete above what it holds.
                    .shrinks => after <= limits.removal + (kept -| limits.hard),
                    // A collection has the room free below the soft
                    // limit, less a byte, and then its own.
                    .collects => growth <= collection_room + ((limits.soft - 1) -| kept),
                };
                if (account.admit(kind, after)) |_| {
                    try std.testing.expect(allowed);
                    try std.testing.expectEqual(after, account.used());
                } else |err| {
                    try std.testing.expectEqual(error.StorageCapacity, err);
                    try std.testing.expect(!allowed);
                    try std.testing.expectEqual(kept, account.used());
                }
            }
        }
    }
}

test "each kind still has room after the kind before it has taken all it can" {
    var account = try holding(0);
    try account.admit(.adds, limits.hard);
    try std.testing.expectError(error.StorageCapacity, account.admit(.adds, limits.hard));
    try account.admit(.removes, declared);
    try std.testing.expectError(error.StorageCapacity, account.admit(.removes, declared + 1));
    try account.admit(.shrinks, limits.removal);
    try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, limits.removal + 1));
    try account.admit(.collects, limits.limit);
    try std.testing.expectError(error.StorageCapacity, account.admit(.collects, limits.limit + 1));
    // The bytes the collection borrowed are the first given back, and adds
    // return once the store is under its soft limit.
    account.observe(limits.removal);
    try account.admit(.collects, limits.limit);
    account.observe(limits.soft);
    try std.testing.expectError(error.StorageCapacity, account.admit(.adds, limits.soft));
    account.observe(limits.soft - 1);
    try account.admit(.adds, limits.soft);
}

test "a store reports refusal exactly when a zero-growth add cannot start, including collection loans" {
    for (0..limits.limit + 1) |kept| {
        for (0..collection_room + 1) |debt| {
            var account = try holding(kept);
            try account.admit(.collects, kept + debt);
            const at = account.standing();
            const refused = if (account.admit(.adds, at.used)) |_| false else |err| switch (err) {
                error.StorageCapacity => true,
            };
            try std.testing.expectEqual(refused, at.addsRefused());
        }
    }
}

test "a collection uses the room free below the soft limit before its own, and leaves every other kind its room" {
    var account = try holding(0);
    try account.admit(.adds, limits.soft - 5);
    // A store with room collects in that room, one byte short of the soft
    // limit, so the collection alone refuses no add.
    try account.admit(.collects, limits.soft - 1);
    try std.testing.expectEqual(@as(u64, 0), account.limiter.collecting);
    try std.testing.expectEqual(limits.soft - 1, account.limiter.kept);
    try account.admit(.adds, limits.soft - 1);
    const top = limits.soft - 1 + collection_room;
    try account.admit(.collects, top);
    try std.testing.expectEqual(collection_room, account.limiter.collecting);
    try std.testing.expectEqual(limits.soft - 1, account.limiter.kept);
    try std.testing.expectError(error.StorageCapacity, account.admit(.collects, top + 1));
    // A collection that has used all it may leaves a delete the whole of
    // the room removals have.
    try account.admit(.shrinks, top + (limits.removal - (limits.soft - 1)));
    try std.testing.expectEqual(limits.removal, account.limiter.kept);
    // Pages a delete freed can stay in the engine's measure until its
    // transaction ends. Found freed at the next measure, they are still
    // the writer's.
    account.observe(top - 2);
    try std.testing.expectEqual(collection_room, account.limiter.collecting);
    try std.testing.expectEqual(limits.soft - 3, account.limiter.kept);
    // A collection step gives back what it borrowed first.
    try account.admit(.collects, top - 3);
    try std.testing.expectEqual(collection_room - 1, account.limiter.collecting);
    // What a finished cycle left borrowed the store keeps, and the next
    // cycle has the whole of the collection's room.
    account.endCollection();
    try std.testing.expectEqual(@as(u64, 0), account.limiter.collecting);
    try std.testing.expectEqual(top - 3, account.used());
    try account.admit(.collects, top - 3 + collection_room);
}

test "a finished collection leaves the limits of a store under its removal limit where they are" {
    var account = try holding(limits.hard - 10);
    try account.admit(.shrinks, limits.removal - 5);
    try account.admit(.collects, limits.removal - 4);
    account.endCollection();
    try std.testing.expectEqual(limits.removal - 4, account.limiter.kept);
    try std.testing.expectEqual(limits.removal, account.limiter.marks.remove_limit);
}

test "a store opened anywhere over its hard limit deletes all the way down" {
    for (limits.hard + 1..2 * limits.limit) |opened| {
        var account = try holding(opened);
        var kept = opened;
        // Each delete takes a few bytes until its transaction ends, then
        // leaves the store one byte smaller.
        while (kept > limits.hard) : (kept -= 1) {
            try account.admit(.shrinks, kept + 3);
            account.observe(kept - 1);
        }
        try std.testing.expectEqual(limits.limit, account.limiter.marks.capacity);
    }
}

test "a store opened over its limits keeps room to free and takes its limits back as it empties" {
    var account = try holding(200);
    try std.testing.expectError(error.StorageCapacity, account.admit(.adds, 200));
    // A declared removal adds bytes, and the store already holds more than
    // its removal limit.
    try std.testing.expectError(error.StorageCapacity, account.admit(.removes, 201));
    try account.admit(.shrinks, 200 + limits.removal - limits.hard);
    try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, 201 + limits.removal - limits.hard));
    try account.admit(.collects, 200 + limits.removal - limits.hard + collection_room);
    account.observe(limits.hard + 1);
    try std.testing.expect(account.limiter.marks.capacity > limits.limit);
    account.observe(limits.hard);
    try std.testing.expectEqual(limits.limit, account.limiter.marks.capacity);
    try std.testing.expectEqual(limits.removal, account.limiter.marks.remove_limit);
    try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, limits.removal + 1));
}

test "a store that grows while over its limits takes the larger limits as it empties" {
    var account = try holding(200);
    try std.testing.expectError(error.StorageCapacity, account.admit(.adds, 200));
    // Still over the larger removal limit, so the room to free stays above
    // what the store holds.
    const larger: size.Limits = .{ .soft = 110, .hard = 130, .removal = 150, .limit = 170 };
    try account.resize(larger);
    try std.testing.expectEqual(larger, account.limits);
    try std.testing.expect(account.limiter.marks.remove_limit > larger.removal);
    try account.admit(.shrinks, 200 + larger.removal - larger.hard);
    account.observe(200);
    // Emptied, it is under the larger limits, not the ones it opened with.
    account.observe(larger.soft - 1);
    try std.testing.expectEqual(larger.limit, account.limiter.marks.capacity);
    try account.admit(.adds, limits.hard + 1);
    try std.testing.expectError(error.InvalidLimits, account.resize(.{ .soft = 10, .hard = 10, .removal = 12, .limit = 13 }));
    try std.testing.expectEqual(larger, account.limits);
}

test "limits out of order or below what the store holds are refused and change nothing" {
    try std.testing.expectError(error.InvalidLimits, size.Account.init(.{ .soft = 0, .hard = 1, .removal = 2, .limit = 3 }));
    try std.testing.expectError(error.InvalidLimits, size.Account.init(.{ .soft = 10, .hard = 10, .removal = 12, .limit = 13 }));
    const under = size.Limits.under(1024 * 1024);
    try std.testing.expect(under.soft < under.hard and under.hard < under.removal and under.removal < under.limit);
    try std.testing.expectEqual(@as(u64, 1024 * 1024), under.limit);
}

test "an account follows new limits, and keeps the ones it has while a collection has borrowed past them" {
    var account = try holding(limits.removal);
    try account.follow(limits, null);
    try std.testing.expectEqual(limits, account.limits);
    try account.admit(.collects, limits.limit);
    const tighter: size.Limits = .{ .soft = 100, .hard = 120, .removal = 150, .limit = 160 };
    try account.follow(tighter, null);
    try std.testing.expectEqual(limits, account.limits);
    account.endCollection();
    try account.follow(tighter, null);
    try std.testing.expectEqual(tighter, account.limits);
    try std.testing.expectError(error.InvalidLimits, account.follow(.{ .soft = 10, .hard = 10, .removal = 12, .limit = 13 }, null));
    try std.testing.expectEqual(tighter, account.limits);
}

test "a store held to its disk has no room past the disk, and deletes have what is left" {
    var account = try size.Account.init(.under(1000));
    account.observe(900);
    // The disk has 20 bytes left, and a store past its hard limit is given
    // those and no more.
    try account.follow(.under(920), 920);
    try std.testing.expectEqual(@as(u64, 920), account.limiter.marks.capacity);
    try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, 921));
    try std.testing.expectError(error.StorageCapacity, account.admit(.adds, 901));
    try account.admit(.shrinks, 920);
    try account.admit(.shrinks, 700);
    // Room came back, and the store's own limits return with it.
    try account.follow(.under(1000), null);
    try std.testing.expectEqual(size.Limits.under(1000), account.limits);
    try account.admit(.adds, 740);
}

test "a delete has the bytes an engine holds back past the limits, and no more" {
    var account = try size.Account.init(.under(1000));
    account.observe(900);
    // The engine refuses past 920 bytes and keeps 32 of them out of the limits.
    try account.follow(.under(888), 920);
    try std.testing.expectError(error.StorageCapacity, account.admit(.adds, 901));
    // One batch has a share of them, so the next delete has pages to write.
    const share = 32 / size.Account.held_back_share;
    try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, 900 + share + 1));
    try account.admit(.shrinks, 900 + share);
    try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, 921));
}

// The engine here gives the bytes a batch freed to the batch after the next,
// as LMDB does. Each batch writes the most the account allows and frees as
// much, so the store never grows, and every batch must still find a share.
test "a store at the bytes its engine holds back always has room for the next delete" {
    const wall = 920;
    const share = 32 / size.Account.held_back_share;
    var account = try size.Account.init(.under(1000));
    // Every byte the engine can hold is in use but the ones it holds back.
    account.observe(wall - 32);
    try account.follow(.under(wall - 32), wall);
    var freed_before: u64 = 0;
    for (0..64) |_| {
        const held = account.used();
        const most = account.limiter.marks.remove_limit - held;
        try std.testing.expect(most >= share);
        try account.admit(.shrinks, held + most);
        try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, held + most + 1));
        try std.testing.expect(account.used() <= wall);
        // The next transaction measures the store without what the batch
        // before this one freed.
        account.observe(account.used() - freed_before);
        freed_before = most;
    }
}

test "a disk that shrinks under a running collection never lends the same pages twice" {
    for (0..collection_room + 1) |borrowed| {
        const used = limits.soft - 1 + borrowed;
        for (0..collection_room + 1) |extra| {
            const wall = used + extra;
            for ([_]u64{ 0, 4, 16, 32 }) |reserve| {
                var account = try holding(limits.soft - 1);
                try account.admit(.collects, used);
                const disk = size.Limits.underReserving(wall, reserve);
                try account.follow(disk, wall);
                try std.testing.expectEqual(disk, account.limits);
                try std.testing.expectEqual(borrowed, account.limiter.collecting);
                for (std.enums.values(size.Kind)) |kind| {
                    try std.testing.expectError(error.StorageCapacity, account.admit(kind, wall + 1));
                    try std.testing.expectEqual(used, account.used());
                }
                // The delete can still use a full share or whatever is left.
                const share = @min(extra, disk.held_back / size.Account.held_back_share);
                try account.admit(.shrinks, used + share);
                account.endCollection();
                try std.testing.expectEqual(used + share, account.used());
            }
        }
    }
}

test "a resize waits for a collection that has borrowed more than the new limits give one" {
    var account = try holding(limits.removal);
    try account.admit(.collects, limits.limit);
    try std.testing.expectEqual(collection_room, account.limiter.collecting);
    const tighter: size.Limits = .{ .soft = 100, .hard = 120, .removal = 150, .limit = 160 };
    try std.testing.expectError(error.Busy, account.resize(tighter));
    try std.testing.expectEqual(limits, account.limits);
    account.endCollection();
    try account.resize(tighter);
    try std.testing.expectEqual(tighter, account.limits);
}

test "limits that change while a store is held past its hard limit give it no more room" {
    var account = try size.Account.init(.under(1000));
    account.observe(900);
    const ceiling = account.limiter.marks.remove_limit;
    var max_bytes: u64 = 992;
    while (max_bytes > 960) : (max_bytes -= 8) {
        try account.follow(.under(max_bytes), null);
        try std.testing.expect(account.limiter.marks.remove_limit <= ceiling);
        // A delete that takes pages grows the store as far as it may.
        try account.admit(.shrinks, account.limiter.marks.remove_limit - 1);
    }
}

// A store resized to the least its engine takes holds every byte but the
// ones held back, with limits that are its own. The engine gives the bytes a
// batch freed to the batch after the next, as in the test under a wall.
test "a store at its least size always has room for the next delete" {
    const held_back = 32;
    const share = held_back / size.Account.held_back_share;
    const least: size.Limits = .underReserving(920, held_back);
    try std.testing.expectEqual(@as(u64, held_back), least.held_back);
    var account = try size.Account.init(least);
    account.observe(least.limit);
    var freed_before: u64 = 0;
    for (0..64) |_| {
        const held = account.used();
        // One batch has a share of the bytes held back and no more.
        const most = @min(share, least.limit + held_back - held);
        try std.testing.expectEqual(@as(u64, share), most);
        try std.testing.expectError(error.StorageCapacity, account.admit(.shrinks, held + most + 1));
        try account.admit(.shrinks, held + most);
        account.observe(account.used() - freed_before);
        freed_before = most;
    }
}

test "a volatile store reports the first size that fits and a refused resize changes nothing" {
    const Volatile = @import("glowcap").loam.Volatile;
    var engine = try Volatile.init(std.testing.allocator, @import("fixture.zig").id, 8192);
    defer engine.deinit();
    _ = try engine.open();
    // Each direct transaction changes the measure before the account sees
    // it. A refused resize must not publish even that pending change.
    const payload: [32]u8 = @splat(0);
    for (0..payload.len) |len| {
        var txn = try engine.beginWrite();
        try txn.put("row", payload[0..len]);
        _ = try txn.commit();
        const original = engine.size;
        try std.testing.expectError(error.InvalidLimits, engine.setLimits(.{ .soft = 6000, .hard = 5000, .removal = 7000, .limit = 8192 }));
        try std.testing.expectEqualDeep(original, engine.size);

        // Cross two full rounding periods. Check admission itself in both
        // directions, independently of the inverse formula.
        const least = engine.leastCapacity();
        try std.testing.expectError(error.CapacityBelowUse, engine.resize(least - 1));
        try engine.resize(least);
        try std.testing.expectEqual(engine.storedBytes(), engine.size.used());
        try engine.resize(8192);
    }
}

test "a volatile overwrite or removal needs no new map slot at commit" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var engine = try @import("glowcap").loam.Volatile.init(failing.allocator(), @import("fixture.zig").id, 8192);
    defer engine.deinit();
    _ = try engine.open();
    // Exercise the same transitions across the map's growth boundaries.
    for (1..33) |n| {
        const key = [_]u8{ 'a', @intCast(n) };
        var add = try engine.beginWrite();
        try add.put(&key, "one");
        _ = try add.commit();
        var edit = try engine.beginWrite();
        const before = try edit.usedBytes();
        try edit.remove(&key);
        try std.testing.expectEqual(before - key.len - 3, try edit.usedBytes());
        try edit.put(&key, "two");
        try std.testing.expectEqual(before, try edit.usedBytes());
        if (n > 1) try edit.remove("missing");
        failing.fail_index = failing.alloc_index;
        _ = try edit.commit();
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(before, engine.storedBytes());
    }
}

test "lifting removal marks near the word limit preserves the collection loan" {
    const top = std.math.maxInt(u64);
    for (1..17) |loan| {
        var account = try size.Account.init(.{ .soft = 8, .hard = 16, .removal = top - loan, .limit = top });
        account.observe(7);
        try account.admit(.collects, 7 + loan);
        account.observe(32 + loan);
        try std.testing.expectEqual(loan, account.limiter.collecting);
        try std.testing.expectEqual(32 + loan, account.used());
        try std.testing.expectEqual(top, account.limiter.marks.capacity);
    }
}

test "a prepared final collection returns its loan only when the write lands" {
    const ticket: @import("fixture.zig").core.Ticket = .{ .store = @fromBackingInt(1), .incarnation = 1, .revision = 1, .sequence = 2 };
    for (0..collection_room + 1) |loan| {
        var account = try holding(limits.soft - 1);
        const used = limits.soft - 1 + loan;
        try account.admit(.collects, used);
        const before = account;
        for ([_]bool{ false, true }) |committed| {
            const receipt = try account.prepare(ticket, .collects, used - 1, true);
            var stale = ticket;
            stale.sequence -= 1;
            try std.testing.expectError(error.StaleCompletion, account.checkTicket(stale));
            try account.checkTicket(ticket);
            try std.testing.expectEqual(receipt, account.proposed());
            try std.testing.expectEqual(before.standing(), account.standing());
            try std.testing.expectError(error.Busy, account.resize(limits));
            account.settle(committed);
            if (!committed) {
                try std.testing.expectEqualDeep(before, account);
            } else {
                try std.testing.expectEqual(receipt, account.standing());
                try std.testing.expectEqual(0, account.limiter.collecting);
            }
        }
    }
}

test "the collection floor is the first valid page count whose reserve covers the loan" {
    for (0..65) |loan| {
        var account = try size.Account.init(.under(1024));
        try account.admit(.collects, account.limits.soft - 1 + loan);
        for ([_]usize{ 0, 8, 32, 1024 }) |reserve| {
            for ([_]usize{ 1, 16, 64 }) |page| {
                const floor = account.collectionFloor(reserve, page);
                try std.testing.expectEqual(0, floor % page);
                try account.takes(.underReserving(floor, reserve));
                const below = size.Limits.underReserving(floor - page, reserve);
                try std.testing.expect(below.soft == below.hard or below.limit - below.removal < loan);
            }
        }
    }
}
