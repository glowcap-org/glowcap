//! LMDB's physical storage behavior: the owner lock file, a full map, map growth, and refusals while a write is open.
const std = @import("std");
const core = @import("loam_core");
const Lmdb = @import("loam_lmdb").Lmdb;
const fixture = @import("engine_fixture");
const f = @import("loam_test_support");

test "loam LMDB keeps one owner lock file across close and reopen" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    const id: core.StoreId = @fromBackingInt(42);
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = id, .mode = .create } });
    const lock_before = try tmp.dir.dir.statFile(std.testing.io, "loam-owner.lock", .{});
    try db.close();
    const lock_after = try tmp.dir.dir.statFile(std.testing.io, "loam-owner.lock", .{});
    try std.testing.expectEqual(lock_before.inode, lock_after.inode);
}

test "loam LMDB map exhaustion aborts the entire write and remains readable" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = 1024 * 1024 });
    defer db.close() catch unreachable;
    const schemas = [_]core.Schema{.{ .id = 7, .version = 1, .max_payload = 128 * 1024, .max_edges = 0 }};
    var limits = f.limits;
    limits.records.max_record_bytes = 129 * 1024;
    limits.resident_bytes = 129 * 1024;
    limits.staging_bytes = 2 * 1024 * 1024;
    var store = try core.Store.init(std.testing.allocator, db.metadata, &schemas, limits);
    defer store.deinit() catch unreachable;
    const payload = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 0x5a);
    try store.begin();
    for (0..8) |_| {
        const id = try store.allocateId();
        try store.putCopying(f.record(id, payload), null);
    }
    try std.testing.expectError(error.StorageCapacity, f.commit(&store, &db));
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.revision);
    try store.begin();
    const id = try store.allocateId();
    try store.putCopying(f.record(id, "after full"), null);
    try f.commit(&store, &db);
    const lease = try f.load(&store, &db, id);
    defer store.release(lease) catch unreachable;
    try std.testing.expectEqualStrings("after full", (try store.view(lease)).payload);
    const before = try db.inspect();
    try db.resize(4 * 1024 * 1024);
    try std.testing.expectEqualStrings("after full", (try store.currentView(lease)).payload);
    try std.testing.expectEqual(@as(usize, 4 * 1024 * 1024), (try db.inspect()).map_bytes);
    try std.testing.expectEqual(before.high_water_bytes, (try db.inspect()).high_water_bytes);
    try store.begin();
    for (0..8) |_| {
        const grown_id = try store.allocateId();
        try store.putCopying(f.record(grown_id, payload), null);
    }
    try f.commit(&store, &db);
    try std.testing.expectEqual(@as(u64, 9), store.metadata.objects);
    try std.testing.expect((try db.inspect()).high_water_bytes > before.map_bytes);
}

const Filled = struct {
    ids: [4096]core.ObjectId = undefined,
    revisions: [4096]u64 = undefined,
    count: usize = 0,
    next: usize = 0,
    /// The most bytes one delete left the store holding past what it held.
    most_written: u64 = 0,

    const schemas = [_]core.Schema{.{ .id = 7, .version = 1, .max_payload = 20 * 1024, .max_edges = 0 }};
    const bytes: [20 * 1024]u8 = @splat(0x5a);
    /// Under half a page, so the map's 256 pages hold far fewer records
    /// than `ids` has room for at any page size.
    fn payload() []const u8 {
        return bytes[0..@min(bytes.len, std.heap.pageSize() / 4096 * 1800)];
    }
    /// A record of five pages where a page is four kibibytes.
    const large = bytes[0 .. 18 * 1024];

    fn limits() core.Store.Limits {
        var result = f.limits;
        result.records.max_record_bytes = 24 * 1024;
        result.resident_bytes = 48 * 1024;
        result.staging_bytes = 256 * 1024;
        return result;
    }

    /// Commit batches of four records until one is refused for room.
    /// `removal` declares each batch a removal, which takes the store past
    /// the limit that stops adds.
    fn fill(self: *Filled, store: *core.Store, db: *Lmdb, removal: bool) !void {
        return self.fillWith(store, db, removal, payload(), 4);
    }

    fn fillWith(self: *Filled, store: *core.Store, db: *Lmdb, removal: bool, record: []const u8, comptime each: usize) !void {
        while (true) {
            try store.begin();
            var batch: [each]core.ObjectId = undefined;
            for (&batch) |*id| {
                id.* = try store.allocateId();
                try store.putCopying(f.record(id.*, record), null);
            }
            if (removal) try store.declareRemoval();
            f.commit(store, db) catch |err| {
                try std.testing.expectEqual(error.StorageCapacity, err);
                return;
            };
            for (batch) |id| {
                self.ids[self.count] = id;
                self.revisions[self.count] = store.metadata.revision;
                self.count += 1;
            }
        }
    }

    /// Delete up to `most` of the records, one for each commit.
    fn delete(self: *Filled, store: *core.Store, db: *Lmdb, most: usize) !void {
        const end = @min(self.count, self.next + most);
        while (self.next < end) : (self.next += 1) {
            const held = held: {
                var write = try db.beginWrite();
                defer write.abort();
                break :held try write.usedBytes();
            };
            try store.begin();
            try store.remove(self.ids[self.next], self.revisions[self.next]);
            try f.commit(store, db);
            self.most_written = @max(self.most_written, db.sizeAccount().used() -| held);
        }
    }
};

test "a full LMDB map still deletes every record, across a reopen, and then takes adds" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    // The room above the hard limit is a share of the map, and a commit
    // needs a few whole pages of it. The same count of pages on every
    // platform keeps that room larger than a commit.
    const map_bytes = 256 * std.heap.pageSize();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = map_bytes });
    var filled: Filled = .{};
    {
        var store = try core.Store.init(std.testing.allocator, db.metadata, &Filled.schemas, Filled.limits());
        defer store.deinit() catch unreachable;
        try filled.fill(&store, &db, false);
        const adds = filled.count;
        try std.testing.expect(adds > 64);
        // Declared removals take the store on to the limit kept for them.
        try filled.fill(&store, &db, true);
        try std.testing.expect(filled.count > adds);
        try std.testing.expect(db.sizeAccount().used() > db.sizeAccount().limits.hard);
        try filled.delete(&store, &db, filled.count / 2);
    }
    try db.close();
    db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .open }, .map_bytes = map_bytes });
    defer db.close() catch unreachable;
    var store = try core.Store.init(std.testing.allocator, db.metadata, &Filled.schemas, Filled.limits());
    defer store.deinit() catch unreachable;
    try filled.delete(&store, &db, filled.count);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
    // A delete writes pages before it frees any, and fewer than the share
    // of the pages held back that one batch has.
    const share = 32 / core.size.Account.held_back_share * std.heap.pageSize();
    try std.testing.expect(filled.most_written != 0 and filled.most_written <= share);
    var again: Filled = .{};
    try again.fill(&store, &db, false);
    try std.testing.expect(again.count > 64);
}

test "an LMDB store resized to its least size still deletes every record" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = 1024 * std.heap.pageSize() });
    defer db.close() catch unreachable;
    var store = try core.Store.init(std.testing.allocator, db.metadata, &Filled.schemas, Filled.limits());
    defer store.deinit() catch unreachable;
    var filled: Filled = .{};
    try filled.fill(&store, &db, false);
    try filled.fill(&store, &db, true);
    // A store filled past the limit for adds shrinks to its least size.
    try db.resize(try db.leastCapacity());
    try filled.delete(&store, &db, filled.count);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
}

test "a rewrite of many pages that a full LMDB store refuses leaves room for the next delete" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = 1024 * 1024 });
    defer db.close() catch unreachable;
    var store = try core.Store.init(std.testing.allocator, db.metadata, &Filled.schemas, Filled.limits());
    defer store.deinit() catch unreachable;
    var filled: Filled = .{};
    // Large records first, then small ones one at a time, so the store ends
    // within a record of each limit.
    try filled.fillWith(&store, &db, false, Filled.large, 1);
    const large = filled.count;
    try std.testing.expect(large >= 8);
    try filled.fillWith(&store, &db, false, Filled.payload(), 1);
    try filled.fillWith(&store, &db, true, Filled.payload(), 1);
    // A store filled to its removal limit is still under it at the next
    // measure, so its limits stay where they were set.
    {
        var write = try db.beginWrite();
        defer write.abort();
        const account = db.sizeAccount();
        account.observe(try write.usedBytes());
        try std.testing.expectEqual(account.limits.limit, account.limiter.marks.capacity);
        try std.testing.expectEqual(account.limits.removal, account.limiter.marks.remove_limit);
    }
    // Replacing eight large records holds the record bytes level, so the
    // batch shrinks by kind, yet it writes forty pages and frees as many.
    // Those freed pages cannot serve the next transaction, and the room
    // above the hard limit is smaller than the batch, so it is refused and
    // every delete still runs.
    try store.begin();
    for (filled.ids[0..8], filled.revisions[0..8]) |id, revision| try store.putCopying(f.record(id, Filled.large), revision);
    try std.testing.expectError(error.StorageCapacity, f.commit(&store, &db));
    try filled.delete(&store, &db, filled.count);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
    try std.testing.expect(filled.most_written <= 32 / core.size.Account.held_back_share * std.heap.pageSize());
}

test "the LMDB measure holds the pages a transaction frees until the commit after it" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = 1024 * 1024 });
    defer db.close() catch unreachable;
    {
        var write = try db.beginWrite();
        defer write.abort();
        try write.put("z-large", Filled.large);
        try std.testing.expectEqual(core.backend.Commit.committed, try write.commit());
    }
    var held: u64 = 0;
    {
        var write = try db.beginWrite();
        defer write.abort();
        held = try write.usedBytes();
        try write.remove("z-large");
        // The value's pages are free, and the next transaction cannot use
        // them, so the store holds no less.
        try std.testing.expect(try write.usedBytes() >= held);
        try std.testing.expectEqual(core.backend.Commit.committed, try write.commit());
    }
    var write = try db.beginWrite();
    defer write.abort();
    try std.testing.expect(try write.usedBytes() + Filled.large.len <= held);
}

test "a full LMDB map that a reader pins deletes again once the reader ends" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = 1024 * 1024 });
    defer db.close() catch unreachable;
    var store = try core.Store.init(std.testing.allocator, db.metadata, &Filled.schemas, Filled.limits());
    defer store.deinit() catch unreachable;
    var filled: Filled = .{};
    try filled.fill(&store, &db, false);
    try filled.fill(&store, &db, true);
    // While the reader holds its snapshot, no page a delete frees can be
    // used again, so the deletes run out of room.
    var reader = try db.beginRead();
    filled.delete(&store, &db, filled.count) catch |err| try std.testing.expectEqual(error.StorageCapacity, err);
    try std.testing.expect(filled.next < filled.count);
    reader.end();
    try filled.delete(&store, &db, filled.count);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
}

test "loam LMDB close retains an active transaction and stops new work" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create } });
    var store = try core.Store.init(std.testing.allocator, db.metadata, &f.schemas, f.limits);
    try store.begin();
    const id = try store.allocateId();
    try store.putCopying(f.record(id, "pending"), null);
    const ticket = try store.prepare();
    const batch = try store.beginWrite(ticket);
    var pending = try db.beginWrite();
    _ = try batch.apply(&pending);
    try std.testing.expectError(error.Busy, db.inspect());
    try std.testing.expectError(error.Busy, db.resize(512 * 1024 * 1024));
    try std.testing.expectError(error.Busy, db.beginCompaction());
    try std.testing.expectError(error.Busy, db.close());
    try std.testing.expectError(error.Closed, db.beginWrite());
    pending.abort();
    try store.completeWrite(ticket, .{ .unchanged = error.Canceled });
    try store.deinit();
    try db.close();
}

test "loam LMDB growth refuses invalid sizes and maps nothing for a large limit" {
    var tmp = try fixture.Temp.init();
    defer tmp.deinit();
    var db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .create }, .map_bytes = 1024 * 1024 });
    const before = try db.inspect();
    // The same size changes nothing. A size below the smallest a store
    // opens with, below the pages in use, or not in whole pages is refused.
    try db.resize(before.map_bytes);
    try std.testing.expectError(error.CapacityBelowUse, db.resize(before.map_bytes / 2));
    try std.testing.expectError(error.InvalidLimits, db.resize(before.map_bytes + 1));
    // The limit must fit a signed file offset, even though nothing is mapped
    // at that size.
    if (@bitSizeOf(usize) >= @bitSizeOf(std.c.off_t)) {
        const impossible = std.math.maxInt(usize) - std.math.maxInt(usize) % before.page_bytes;
        try std.testing.expectError(error.InvalidLimits, db.resize(impossible));
    }
    try std.testing.expectEqual(before.map_bytes, (try db.inspect()).map_bytes);
    const large: usize = if (@bitSizeOf(usize) >= 64) 64 * 1024 * 1024 * 1024 else 1024 * 1024 * 1024;
    try db.resize(large);
    try std.testing.expectEqual(large, (try db.inspect()).map_bytes);
    // A store shrinks to any size that still holds its pages, and its
    // limits follow.
    const smaller = 2 * before.map_bytes;
    try db.resize(smaller);
    try std.testing.expectEqual(smaller, (try db.inspect()).map_bytes);
    try std.testing.expect(db.sizeAccount().standing().limits.limit <= smaller);
    try std.testing.expectError(error.CapacityBelowUse, db.resize(before.high_water_bytes - before.page_bytes));
    try std.testing.expectEqual(@max(before.high_water_bytes + 32 * before.page_bytes, core.backend.min_capacity_bytes), try db.leastCapacity());
    try db.close();
    db = try Lmdb.open(tmp.path, .{ .opening = .{ .id = f.id, .mode = .open }, .map_bytes = before.map_bytes });
    defer db.close() catch unreachable;
    try std.testing.expectEqual(before.map_bytes, (try db.inspect()).map_bytes);
    try std.testing.expect(db.metadata.incarnation > 1);
}
