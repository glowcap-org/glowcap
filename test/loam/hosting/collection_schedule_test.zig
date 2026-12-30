//! The collection an attachment schedules: when a cycle starts, how a failed step is tried again, and stopping.
const std = @import("std");
const f = @import("fixture.zig");
const Worker = f.hosting.Worker;

test "loam attached collection reclaims only unreachable records and stops between growth intervals" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    try std.testing.expectError(error.InvalidLimits, owner.collectAfter(owner.store.metadata.record_bytes, 1, 0));
    try owner.collectAfter(owner.store.metadata.record_bytes, 1, 2);
    try std.testing.expectError(error.Busy, owner.collectAfter(owner.store.metadata.record_bytes, 1, 2));
    try store.begin();
    const records = @import("../core/fixture.zig");
    const kept = try store.allocateId();
    try store.putCopying(records.record(kept, "held"), null);
    try store.putCopying(records.record(try store.allocateId(), "garbage"), null);
    _ = try owner.submit();
    const first = (try owner.nextWrite()).?;
    try owner.completeWrite(first.ticket, fixture.data.backend.commit(first));
    const retention = try store.retain(kept);
    defer store.releaseRetention(retention) catch unreachable;

    try owner.advance();
    const batch = (try owner.nextWrite()).?;
    try std.testing.expectEqual(@as(usize, 2), batch.collection.?.work_limit);
    // A step refused for room is tried again at half the size, and only
    // the smallest step's refusal is reported.
    try owner.completeWrite(batch.ticket, .{ .unchanged = error.StorageCapacity });
    try owner.advance();
    const smaller = (try owner.nextWrite()).?;
    try std.testing.expectEqual(@as(usize, 1), smaller.collection.?.work_limit);
    try std.testing.expectError(error.StorageCapacity, owner.completeWrite(smaller.ticket, .{ .unchanged = error.StorageCapacity }));
    try std.testing.expect(!owner.hasPendingWork());
    try std.testing.expect(!try owner.advanceProgress());
    // A refused write gave the smallest step no room, so it is not tried again.
    try refuseWrite(owner, store);
    try std.testing.expect(!owner.hasPendingWork());
    // An engine can grow without a metadata commit. Each signal earns
    // one bounded retry, even between dispatch and delivery of a failure.
    store.capacityChanged();
    for (0..2) |attempt| {
        try std.testing.expect(owner.hasPendingWork());
        try owner.advance();
        const retry = (try owner.nextWrite()).?;
        try std.testing.expectEqual(@as(usize, 1), retry.collection.?.work_limit);
        if (attempt == 0) store.capacityChanged();
        try std.testing.expectError(error.StorageCapacity, owner.completeWrite(retry.ticket, .{ .unchanged = error.StorageCapacity }));
    }
    try std.testing.expect(!owner.hasPendingWork());
    // Another attachment's commit can have made the room.
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    try store.begin();
    const added = try store.allocateId();
    try store.putCopying(records.record(added, "sibling"), null);
    _ = try sibling.submit();
    const other = (try sibling.nextWrite()).?;
    try sibling.completeWrite(other.ticket, fixture.data.backend.commit(other));
    try std.testing.expect(owner.hasPendingWork());
    try owner.advance();
    const retried = (try owner.nextWrite()).?;
    try std.testing.expectEqual(@as(usize, 1), retried.collection.?.work_limit);
    try std.testing.expectError(error.StorageCapacity, owner.completeWrite(retried.ticket, .{ .unchanged = error.StorageCapacity }));
    try std.testing.expect(!owner.hasPendingWork());
    // A commit that leaves fewer record bytes freed room, so the step is
    // tried whole again.
    try store.begin();
    try store.remove(added, store.metadata.revision);
    _ = try sibling.submit();
    const removal = (try sibling.nextWrite()).?;
    try sibling.completeWrite(removal.ticket, fixture.data.backend.commit(removal));
    try owner.advance();
    const whole = (try owner.nextWrite()).?;
    try std.testing.expectEqual(@as(usize, 2), whole.collection.?.work_limit);
    try owner.completeWrite(whole.ticket, .{ .unchanged = error.StorageCapacity });

    var result: f.Capture = .{};
    try fixture.send("add", &.{.{ .integer = 4 }}, &result);
    try fixture.drain();
    try std.testing.expectEqual(@as(?i64, 4), result.value);
    try std.testing.expectEqual(@as(u64, 2), store.metadata.objects);
    try std.testing.expect(store.metadata.collection.phase == .idle);
    try std.testing.expect(!try owner.advanceProgress());
    const lease = try records.load(store, &fixture.data.backend, kept);
    try store.release(lease);
}

/// Stage one record and complete its write as refused for room.
fn refuseWrite(attached: anytype, store: anytype) !void {
    const records = @import("../core/fixture.zig");
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "refused"), null);
    _ = try attached.submit();
    const batch = (try attached.nextWrite()).?;
    try attached.completeWrite(batch.ticket, .{ .unchanged = error.StorageCapacity });
}

test "a write refused for room starts one collection cycle, and no other until a record could be unreachable" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    const records = @import("../core/fixture.zig");
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "garbage"), null);
    const held = try store.allocateId();
    try store.putCopying(records.record(held, "garbage a retention holds"), null);
    _ = try owner.submit();
    const first = (try owner.nextWrite()).?;
    try owner.completeWrite(first.ticket, fixture.data.backend.commit(first));
    const retention = try store.retain(held);
    const objects = store.metadata.objects;
    // The records would have to grow far past any store before a cycle is
    // due on growth alone.
    try owner.collectAfter(store.metadata.record_bytes, 1 << 40, 64);
    try std.testing.expect(!owner.hasPendingWork());

    try refuseWrite(owner, store);
    try std.testing.expect(owner.hasPendingWork());
    for (0..64) |_| {
        try owner.advance();
        const batch = (try owner.nextWrite()) orelse break;
        try std.testing.expect(batch.collection != null);
        try owner.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
    }
    try std.testing.expect(store.metadata.collection.phase == .idle);
    try std.testing.expect(store.metadata.objects < objects);
    try std.testing.expect(!owner.hasPendingWork());
    // Nothing was committed since that cycle, so it has nothing new to find.
    try refuseWrite(owner, store);
    try std.testing.expect(!owner.hasPendingWork());
    // A retention that began after the cycle kept nothing from it.
    try store.releaseRetention(try store.retain(held));
    try refuseWrite(owner, store);
    try std.testing.expect(!owner.hasPendingWork());
    // One the cycle kept as a root commits nothing when it ends, and leaves
    // its record for the next cycle to find.
    try store.releaseRetention(retention);
    try refuseWrite(owner, store);
    try std.testing.expect(owner.hasPendingWork());
}

test "a store near full collects with no schedule from its embedder, and takes one later" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    const records = @import("../core/fixture.zig");
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "garbage"), null);
    _ = try owner.submit();
    const first = (try owner.nextWrite()).?;
    var committed = fixture.data.backend.commit(first);
    try std.testing.expect(!committed.committed.size.?.nearFull());
    // The engine says the store is near its soft limit.
    committed.committed.size = .{ .used = 90, .soft = 100, .limits = .{ .soft = 100, .hard = 120, .removal = 140, .limit = 160 } };
    const objects = committed.committed.metadata.objects;
    try owner.completeWrite(first.ticket, committed);
    try std.testing.expect(owner.hasPendingWork());
    try std.testing.expectEqual(@as(u64, 90), store.size.?.used);
    try std.testing.expect(!store.size.?.addsRefused());
    var steps: usize = 0;
    for (0..64) |_| {
        try owner.advance();
        const batch = (try owner.nextWrite()) orelse break;
        try std.testing.expectEqual(f.hosting.Attachment.own_collection_work, batch.collection.?.work_limit);
        try owner.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
        steps += 1;
    }
    try std.testing.expect(steps != 0);
    try std.testing.expect(store.metadata.collection.phase == .idle);
    try std.testing.expect(store.metadata.objects < objects);
    try std.testing.expect(!owner.hasPendingWork());
    // The embedder's schedule replaces the store's own, once.
    try owner.collectAfter(store.metadata.record_bytes, 1 << 40, 2);
    try std.testing.expectError(error.Busy, owner.collectAfter(store.metadata.record_bytes, 1 << 40, 2));
    // A stopped attachment starts none for a refused write, and another does.
    try owner.collectStop();
    try std.testing.expect(store.schedule == null);
    try refuseWrite(owner, store);
    try std.testing.expect(store.schedule == null and !owner.hasPendingWork());
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    try refuseWrite(sibling, store);
    try std.testing.expect(store.schedule.?.own and sibling.hasPendingWork() and !owner.hasPendingWork());
}

test "the attachment an embedder asks runs the schedule, and only it stops or ends it" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    // The store starts its own collection on the first attachment.
    try refuseWrite(owner, store);
    try std.testing.expect(store.schedule.?.own and owner.holdsSchedule());
    // The embedder asks a second, which runs the schedule from here.
    const asked = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    try asked.collectAfter(0, 1 << 40, 2);
    try std.testing.expect(!store.schedule.?.own and asked.holdsSchedule() and !owner.holdsSchedule());
    try std.testing.expect(!owner.hasPendingWork());
    try std.testing.expect(!try owner.advanceProgress());
    // A stop from the attachment that does not run it leaves it running.
    try owner.collectStop();
    try std.testing.expect(asked.holdsSchedule());
    try std.testing.expectError(error.Busy, owner.collectAfter(0, 1 << 40, 2));
    // So does that attachment's close.
    const third = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    try third.destroy();
    try std.testing.expect(asked.holdsSchedule());
    // The attachment that was asked stops what it scheduled.
    try asked.collectStop();
    try std.testing.expect(store.schedule == null);
    try asked.collectAfter(0, 1 << 40, 2);
    try asked.destroy();
    try std.testing.expect(store.schedule == null);
}

test "a collection handoff retries the refused batch within the new work limit" {
    for ([_]usize{ 1, 8, 256 }) |work| {
        var fixture: f.Fixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        const owner = fixture.attached;
        const store = owner.store;
        const asked = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
        defer asked.destroy() catch unreachable;
        try refuseWrite(owner, store);
        try owner.advance();
        const batch = (try owner.nextWrite()).?;
        const sent = batch.collection.?.work_limit;
        try std.testing.expect(sent > 1);
        try asked.collectAfter(0, 1, work);
        try owner.completeWrite(batch.ticket, .{ .unchanged = error.StorageCapacity });
        try std.testing.expect(asked.hasPendingWork());
        try asked.advance();
        const retry = (try asked.nextWrite()).?;
        try std.testing.expectEqual(@min(work, sent / 2), retry.collection.?.work_limit);
        try asked.completeWrite(retry.ticket, fixture.data.backend.commit(retry));
    }
}

test "a closing attachment starts no collection for the write it still finishes" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    const records = @import("../core/fixture.zig");
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "last"), null);
    _ = try owner.submit();
    const batch = (try owner.nextWrite()).?;
    // A close stops collection first, then waits for the write.
    try owner.collectStop();
    try owner.completeWrite(batch.ticket, .{ .unchanged = error.StorageCapacity });
    try std.testing.expect(store.near_full);
    try std.testing.expect(store.schedule == null and !owner.hasPendingWork());
    try std.testing.expect(!try owner.advanceProgress());
}

test "a write another attachment had refused for room starts the scheduled collection" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    try owner.collectAfter(store.metadata.record_bytes, 1 << 40, 64);
    try std.testing.expect(!owner.hasPendingWork());
    try refuseWrite(sibling, store);
    try std.testing.expect(owner.hasPendingWork());
    try owner.advance();
    const batch = (try owner.nextWrite()).?;
    try std.testing.expect(batch.collection != null);
    try owner.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
}

test "a collection step that fails for another cause is tried again after a commit" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    const records = @import("../core/fixture.zig");
    try owner.collectAfter(store.metadata.record_bytes, 1, 2);
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "garbage"), null);
    _ = try owner.submit();
    const first = (try owner.nextWrite()).?;
    try owner.completeWrite(first.ticket, fixture.data.backend.commit(first));
    try owner.advance();
    const batch = (try owner.nextWrite()).?;
    try std.testing.expect(batch.collection != null);
    try std.testing.expectError(error.OutOfMemory, owner.completeWrite(batch.ticket, .{ .unchanged = error.OutOfMemory }));
    try std.testing.expect(!owner.hasPendingWork());
    // The write can be another attachment's, and only one attachment
    // schedules collection for a store.
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    try std.testing.expectError(error.Busy, sibling.collectAfter(0, 1, 2));
    try refuseWrite(sibling, store);
    try std.testing.expect(owner.hasPendingWork());

    // A step that fails after the cycle began leaves the cycle to go on,
    // and what it finds is still everything there was to find.
    try owner.advance();
    const began = (try owner.nextWrite()).?;
    try owner.completeWrite(began.ticket, fixture.data.backend.commit(began));
    try std.testing.expect(store.metadata.collection.phase != .idle);
    try owner.advance();
    const failed = (try owner.nextWrite()).?;
    try std.testing.expectError(error.OutOfMemory, owner.completeWrite(failed.ticket, .{ .unchanged = error.OutOfMemory }));
    try refuseWrite(owner, store);
    for (0..64) |_| {
        try owner.advance();
        const step = (try owner.nextWrite()) orelse break;
        try owner.completeWrite(step.ticket, fixture.data.backend.commit(step));
    }
    try std.testing.expect(store.metadata.collection.phase == .idle);
    try refuseWrite(owner, store);
    try std.testing.expect(!owner.hasPendingWork());
}

test "another attachment schedules collection once the first stops or closes" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    try owner.collectAfter(0, 1 << 40, 2);
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    try std.testing.expectError(error.Busy, sibling.collectAfter(0, 1 << 40, 2));
    try owner.collectStop();
    try sibling.collectAfter(0, 1 << 40, 2);
    try std.testing.expectError(error.Busy, owner.collectAfter(0, 1 << 40, 2));
    try sibling.destroy();
    try owner.collectAfter(0, 1 << 40, 2);
}

test "a stop made while another attachment writes finishes on the next advance" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    const records = @import("../core/fixture.zig");
    try owner.collectAfter(0, 1 << 40, 2);
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "written"), null);
    _ = try sibling.submit();
    const batch = (try sibling.nextWrite()).?;
    try owner.collectStop();
    try std.testing.expect(!owner.hasPendingWork());
    try sibling.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
    try std.testing.expectError(error.Busy, sibling.collectAfter(0, 1 << 40, 2));
    try std.testing.expect(owner.hasPendingWork());
    try owner.advance();
    try std.testing.expect(!owner.hasPendingWork());
    try sibling.collectAfter(0, 1 << 40, 2);
}

test "loam attached collection answers a finished write before it takes its turn" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    try owner.collectAfter(0, 1, 2);
    var result: f.Capture = .{};
    try fixture.send("add", &.{.{ .integer = 4 }}, &result);
    const written = for (0..16) |_| {
        try fixture.host.vat.drive();
        try owner.advance();
        if (try owner.nextWork()) |work| switch (work) {
            .read => |request| try owner.completeRead(request.ticket, fixture.data.backend.read(request)),
            .lookup => |request| try owner.completeLookup(request.ticket, fixture.data.backend.lookup(request)),
            .write => |batch| {
                try owner.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
                if (batch.collection == null) break true;
            },
        };
    } else false;
    try std.testing.expect(written);
    try owner.advance();
    const batch = (try owner.nextWrite()).?;
    try std.testing.expect(batch.collection != null);
    try fixture.host.vat.drive();
    try std.testing.expectEqual(@as(?i64, 4), result.value);
    try owner.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
    try fixture.drain();
}

test "loam attached collection stopped mid cycle sends no further batch" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    try owner.collectStop();
    try owner.collectAfter(0, 1, 1);
    try owner.advance();
    const first = (try owner.nextWrite()).?;
    try std.testing.expect(first.collection != null);
    // Stopped with a batch at the worker: that batch finishes and is the last.
    try owner.collectStop();
    try std.testing.expectError(error.Busy, owner.collectAfter(0, 1, 1));
    try owner.completeWrite(first.ticket, fixture.data.backend.commit(first));
    try std.testing.expect(store.metadata.collection.phase != .idle);
    try owner.advance();
    try std.testing.expect((try owner.nextWrite()) == null);
    try std.testing.expect(!owner.hasPendingWork());
    try std.testing.expect(!owner.holdsSchedule() and store.schedule == null and store.collector == null);
    // The next collector restarts the unfinished cycle.
    try owner.collectAfter(0, 1, 1);
    try owner.advance();
    const again = (try owner.nextWrite()).?;
    try std.testing.expect(again.collection != null);
    try owner.completeWrite(again.ticket, fixture.data.backend.commit(again));
    try owner.collectStop();
    try std.testing.expect(!owner.holdsSchedule() and store.schedule == null);
    try fixture.drain();
}

test "loam attached collection recovers an uncertain batch before serving a waiting call" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    try owner.collectAfter(owner.store.metadata.record_bytes, 1, 2);
    try store.begin();
    try store.putCopying(@import("../core/fixture.zig").record(try store.allocateId(), "obsolete"), null);
    _ = try owner.submit();
    const first = (try owner.nextWrite()).?;
    try owner.completeWrite(first.ticket, fixture.data.backend.commit(first));
    try owner.advance();
    const batch = (try owner.nextWrite()).?;
    try std.testing.expect(batch.collection != null);
    try std.testing.expect(fixture.data.backend.commit(batch) == .committed);
    try owner.completeWrite(batch.ticket, .unknown);
    var result: f.Capture = .{};
    try fixture.send("get", &.{}, &result);
    try std.testing.expect(owner.awaitsRecovery());
    try fixture.drain();
    try std.testing.expectEqual(@as(?i64, 0), result.value);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
    try std.testing.expect(!owner.hasPendingWork());
}

test "loam attached collection releases its journal when the scheduler detaches between batches" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const store = &fixture.data.store;
    store.limits.max_collection_roots = 4;
    const scheduler = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    try scheduler.collectAfter(0, 1, 1);
    try scheduler.advance();
    const batch = (try scheduler.nextWrite()).?;
    try std.testing.expectError(error.Busy, scheduler.destroy());
    try scheduler.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
    try std.testing.expect(store.metadata.collection.tracing());
    try scheduler.destroy();
    for (0..8) |_| {
        const transient = try store.retain(fixture.id);
        try store.releaseRetention(transient);
    }
    try fixture.attached.collectAfter(0, 1, 1);
    try fixture.drain();
    try std.testing.expectEqual(.idle, store.metadata.collection.phase);
    try std.testing.expectEqual(@as(u64, 1), store.metadata.objects);
}

test "loam attached collection does not wait out a pending call once its journal is half spent" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    store.limits.max_collection_roots = 4;
    try owner.collectAfter(owner.store.metadata.record_bytes, 1, 1);
    try store.begin();
    const records = @import("../core/fixture.zig");
    const kept = try store.allocateId();
    try store.putCopying(records.record(kept, "read while tracing"), null);
    _ = try owner.submit();
    var slot: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slot, 1);
    try worker.drive(owner, &fixture.data.backend);
    try owner.advance();
    try worker.drive(owner, &fixture.data.backend);
    try std.testing.expect(store.metadata.collection.tracing());
    var reply: f.Capture = .{};
    try fixture.send("add", &.{.{ .integer = 3 }}, &reply);
    try fixture.host.vat.drive();
    for (0..2) |_| {
        const transient = try store.retain(kept);
        try store.releaseRetention(transient);
    }
    try std.testing.expect(store.collectionPressed());
    try owner.advance();
    const batch = (try owner.nextWrite()).?;
    try std.testing.expect(batch.collection != null);
    try owner.completeWrite(batch.ticket, fixture.data.backend.commit(batch));
    try std.testing.expect(!store.collectionPressed());
    try fixture.drain();
    try std.testing.expectEqual(@as(?i64, 3), reply.value);
}

test "loam attached collection releases journal pressure after a later refusal and retraces new holders" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const owner = fixture.attached;
    const store = &fixture.data.store;
    store.limits.max_collection_roots = 4;
    try owner.collectAfter(owner.store.metadata.record_bytes, 1, 1);
    try store.begin();
    const records = @import("../core/fixture.zig");
    const kept = try store.allocateId();
    try store.putCopying(records.record(kept, "retained after refusal"), null);
    try store.putCopying(records.record(try store.allocateId(), "garbage"), null);
    _ = try owner.submit();
    var slot: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slot, 1);
    try worker.drive(owner, &fixture.data.backend);
    try owner.advance();
    try worker.drive(owner, &fixture.data.backend);
    try std.testing.expect(store.metadata.collection.tracing());
    try owner.advance();
    const refused = (try owner.nextWrite()).?;
    try std.testing.expectError(error.StorageCapacity, owner.completeWrite(refused.ticket, .{ .unchanged = error.StorageCapacity }));
    try std.testing.expect(!try owner.advanceProgress());
    for (0..8) |_| {
        const transient = try store.retain(kept);
        try store.releaseRetention(transient);
    }
    const held = try store.retain(kept);
    defer store.releaseRetention(held) catch unreachable;
    var reply: f.Capture = .{};
    try fixture.send("add", &.{.{ .integer = 3 }}, &reply);
    try fixture.drain();
    try std.testing.expectEqual(@as(?i64, 3), reply.value);
    try std.testing.expectEqual(@as(u64, 2), store.metadata.objects);
    const lease = try records.load(store, &fixture.data.backend, kept);
    try store.release(lease);
}
