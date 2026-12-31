//! Tracing preserves current and historical authority while reclaiming cycles.
//! Disabling the sweep insertion barrier fails the late-edge scenario: it
//! loses both reachable descendants.
const std = @import("std");
const f = @import("fixture.zig");
const core = f.core;

const step = f.collectionStep;
const collect = f.collect;

test "loam collection reclaims cycles and weak targets without loading actors" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    const root = try store.allocateId();
    const child = try store.allocateId();
    const a = try store.allocateId();
    const b = try store.allocateId();
    var r = f.record(root, "root");
    r.rooted = true;
    r.edges = &.{ .{ .target = child }, .{ .target = a, .strength = .weak } };
    try store.putCopying(r, null);
    r = f.record(child, "child");
    r.edges = &.{.{ .target = root }};
    try store.putCopying(r, null);
    r = f.record(a, "cycle a");
    r.edges = &.{.{ .target = b }};
    try store.putCopying(r, null);
    r = f.record(b, "cycle b");
    r.edges = &.{.{ .target = a }};
    try store.putCopying(r, null);
    try f.commit(store, &fixture.backend);
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 2), store.metadata.objects);
    try std.testing.expectEqual(@as(u64, 2), store.metadata.collection.reclaimed_objects);
    try std.testing.expectEqual(@as(usize, 0), store.cache.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 3), fixture.backend.rows.count()); // Two objects and metadata; no leftover marks.
    try std.testing.expectError(error.Gone, f.load(store, &fixture.backend, a));
}

test "loam collection shades a new edge from an already scanned root before sweep" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    const root = try store.allocateId();
    const child = try store.allocateId();
    const leaf = try store.allocateId();
    var r = f.record(root, "root");
    r.rooted = true;
    try store.putCopying(r, null);
    r = f.record(child, "child");
    r.edges = &.{.{ .target = leaf }};
    try store.putCopying(r, null);
    try store.putCopying(f.record(leaf, "leaf"), null);
    try f.commit(store, &fixture.backend);
    while (store.metadata.collection.phase != .sweep) try step(store, &fixture.backend, 1);
    try step(store, &fixture.backend, 1); // Root is now behind the sweep cursor.
    try store.begin();
    r = f.record(root, "root");
    r.rooted = true;
    r.edges = &.{.{ .target = child }};
    try store.putCopying(r, 1);
    try f.commit(store, &fixture.backend);
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 3), store.metadata.objects);
}

test "loam collection retains old snapshot edges and checked live custody" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    const parent = try store.allocateId();
    const child = try store.allocateId();
    var r = f.record(parent, "old");
    r.edges = &.{.{ .target = child }};
    try store.putCopying(r, null);
    try store.putCopying(f.record(child, "child"), null);
    try f.commit(store, &fixture.backend);
    const old = try f.load(store, &fixture.backend, parent);
    try store.begin();
    try store.putCopying(f.record(parent, "new"), 1);
    try f.commit(store, &fixture.backend);
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 2), store.metadata.objects);
    try std.testing.expectEqualStrings("old", (try store.view(old)).payload);
    const retained = try store.retain(child);
    try store.release(old);
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
    try store.releaseRetention(retained);
    try std.testing.expectError(error.InvalidRetention, store.releaseRetention(retained));
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
}

test "loam collection admits a late live root before a sweep and fences worker ownership" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    const id = try store.allocateId();
    try store.putCopying(f.record(id, "live"), null);
    try f.commit(store, &fixture.backend);
    while (store.metadata.collection.phase != .sweep) try step(store, &fixture.backend, 1);
    const retained = try store.retain(id);
    const ticket = try store.prepareCollection(2);
    try std.testing.expectError(error.Busy, store.retain(id));
    try std.testing.expectError(error.Busy, store.acquire(id));
    try std.testing.expectError(error.Busy, store.deinit());
    const batch = try store.beginWrite(ticket);
    const outcome = fixture.backend.commit(batch);
    try std.testing.expect(outcome == .committed);
    try store.completeWrite(ticket, .unknown);
    try std.testing.expectError(error.RecoveryRequired, store.retain(id));
    try store.resolve(ticket, try fixture.backend.recover(try store.recoveryBatch()));
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
    try store.releaseRetention(retained);
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
}

test "loam collection preparation unwinds allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
}

fn allocationScenario(allocator: std.mem.Allocator) !void {
    var fixture = try f.Fixture.init(allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    errdefer if (store.phase == .staging) store.abort() catch unreachable;
    const id = try store.allocateId();
    try store.putCopying(f.record(id, "held"), null);
    try f.commit(store, &fixture.backend);
    const root = try store.retain(id);
    defer store.releaseRetention(root) catch unreachable;
    const ticket = try store.prepareCollection(64);
    const outcome = fixture.backend.commit(try store.beginWrite(ticket));
    try store.completeWrite(ticket, outcome);
    if (outcome == .unchanged) return outcome.unchanged;
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
}

test "loam collection capacity failure aborts the whole tracing batch" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    const id = try store.allocateId();
    var r = f.record(id, "root");
    r.rooted = true;
    r.edges = &.{.{ .target = id }};
    try store.putCopying(r, null);
    try f.commit(store, &fixture.backend);
    const before = store.metadata;
    // Root tracing needs marker/queue storage beyond the existing rows, and
    // these limits leave it none.
    const held = fixture.backend.storedBytes();
    try fixture.backend.setLimits(.{ .soft = held - 1, .hard = held, .removal = held, .limit = held });
    try std.testing.expectError(error.StorageCapacity, step(store, &fixture.backend, 3));
    try std.testing.expectEqualDeep(before, store.metadata);
    try std.testing.expectEqual(@as(usize, 2), fixture.backend.rows.count());
    try fixture.backend.setLimits(.under(1024 * 1024));
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
}

test "a store that writes have filled still deletes and collects" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    const backend = &fixture.backend;
    try store.begin();
    const root = try store.allocateId();
    var r = f.record(root, "root");
    r.rooted = true;
    r.edges = &.{.{ .target = root }};
    try store.putCopying(r, null);
    try f.commit(store, backend);
    const empty = backend.storedBytes();
    const limits: @TypeOf(backend.*).Limits = .{ .soft = empty + 16 * 1024, .hard = empty + 24 * 1024, .removal = empty + 24 * 1024, .limit = empty + 64 * 1024 };
    try backend.setLimits(limits);

    // Unreachable records are written until the store refuses one.
    const payload: [256]u8 = @splat(0x5a);
    var last: core.ObjectId = root;
    var last_revision: u64 = 0;
    var written: usize = 0;
    while (true) : (written += 1) {
        try store.begin();
        const id = try store.allocateId();
        try store.putCopying(f.record(id, &payload), null);
        f.commit(store, backend) catch |err| {
            try std.testing.expectEqual(error.StorageCapacity, err);
            break;
        };
        last = id;
        last_revision = store.metadata.revision;
    }
    try std.testing.expect(written > 8);
    // The refusal came at the soft limit, a record's size past it at most.
    try std.testing.expect(backend.storedBytes() >= limits.soft and backend.storedBytes() < limits.soft + 1024);

    // The store is left no room at all under its hard limit. A delete
    // shrinks it, and tracing the root adds marks above the hard limit.
    const full = backend.storedBytes();
    try backend.setLimits(.{ .soft = full - 1, .hard = full, .removal = full, .limit = limits.limit });
    try store.begin();
    try store.remove(last, last_revision);
    try f.commit(store, backend);
    try std.testing.expect(backend.storedBytes() < full);
    const after_delete = backend.storedBytes();
    try backend.setLimits(.{ .soft = after_delete - 1, .hard = after_delete, .removal = after_delete, .limit = limits.limit });
    // A first small step only traces, so it only adds bytes.
    try step(store, backend, 3);
    try std.testing.expect(backend.storedBytes() > after_delete);
    try collect(store, backend);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
    try std.testing.expectEqual(empty, backend.storedBytes());

    // With the room back, the write that was refused is accepted.
    try backend.setLimits(limits);
    try store.begin();
    try store.putCopying(f.record(try store.allocateId(), &payload), null);
    try f.commit(store, backend);
}

test "loam collection at the soft limit preserves packed roots and reclaims an orphan" {
    var roots: [32]core.ObjectId = undefined;
    var limits = f.limits;
    limits.max_changes = roots.len + 1;
    var fixture = try f.Fixture.initWith(std.testing.allocator, limits);
    defer fixture.deinit();
    const store = &fixture.store;
    const backend = &fixture.backend;

    try store.begin();
    const orphan = try store.allocateId();
    for (&roots, 0..) |*root, index| {
        root.* = try store.allocateId();
        var record = f.record(root.*, "");
        record.rooted = true;
        if (index % 2 == 0) record.edges = &.{.{ .target = orphan, .strength = .weak }};
        try store.putCopying(record, null);
    }
    try store.putCopying(f.record(orphan, ""), null);
    try f.commit(store, backend);

    // A capacity divisible by 16 puts the soft limit at twelve of those
    // sixteenths. Keep the rows within eleven bytes of the soft limit.
    const before = backend.storedBytes();
    const sixteenth = try std.math.divCeil(usize, before, 12);
    try backend.resize(16 * sixteenth);
    for (0..1024) |_| {
        try step(store, backend, 1);
        if (store.metadata.collection.phase == .idle) break;
    } else return error.CollectionDidNotFinish;

    try std.testing.expectEqual(@as(u64, 1), store.metadata.collection.reclaimed_objects);
    try std.testing.expect(backend.storedBytes() < before);
    try std.testing.expectError(error.Gone, f.load(store, backend, orphan));
    for (roots) |root| {
        const lease = try f.load(store, backend, root);
        defer store.release(lease) catch unreachable;
        try std.testing.expect((try store.view(lease)).rooted);
    }
}

test "loam collection cannot use an incomplete root snapshot when root capacity is exhausted" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    const id: core.ObjectId = .{ .store = f.id, .incarnation = 1, .sequence = 1 };
    const retained = try store.retain(id);
    defer store.releaseRetention(retained) catch unreachable;
    store.limits.max_collection_roots = 0;
    try std.testing.expectError(error.RetentionCapacity, store.prepareCollection(1));
    try std.testing.expectEqual(.idle, store.phase);
    try std.testing.expectError(error.Busy, store.deinit());
}

test "loam collection retains a pending read until its stale completion is retired" {
    var fixture = try f.Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;
    try store.begin();
    const id = try store.allocateId();
    try store.putCopying(f.record(id, "pending"), null);
    try f.commit(store, &fixture.backend);
    const read = (try store.acquire(id)).read;
    const result = fixture.backend.read(read);
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
    try std.testing.expectError(error.StaleCompletion, store.completeRead(read.ticket, result));
    try collect(store, &fixture.backend);
    try std.testing.expectEqual(@as(u64, 0), store.metadata.objects);
}
