//! `hosting.Worker` slot and reader admission, recovery exclusion, and completion order.
const std = @import("std");
const f = @import("fixture.zig");
const Worker = f.hosting.Worker;

fn driveUntilQuiet(fixture: *f.Fixture, worker: *Worker) !void {
    for (0..64) |_| {
        _ = try fixture.host.vat.driveIngressBudgeted(.local, 64);
        try fixture.attached.advance();
        try worker.drive(fixture.attached, &fixture.data.backend);
        if (!fixture.attached.hasPendingWork()) return;
    }
    return error.DidNotQuiesce;
}

/// The loop every Zig consumer wrote before the worker. It is the reference
/// `drive` must match.
fn handUntilQuiet(fixture: *f.Fixture) !void {
    for (0..64) |_| {
        _ = try fixture.host.vat.driveIngressBudgeted(.local, 64);
        try fixture.attached.advance();
        while (try fixture.attached.nextWork()) |work| switch (work) {
            .read => |request| try fixture.attached.completeRead(request.ticket, fixture.data.backend.read(request)),
            .lookup => |request| try fixture.attached.completeLookup(request.ticket, fixture.data.backend.lookup(request)),
            .write => |batch| try fixture.attached.completeWrite(batch.ticket, fixture.data.backend.commit(batch)),
        };
        if (!fixture.attached.hasPendingWork()) return;
    }
    return error.DidNotQuiesce;
}

fn queueAdd(fixture: *f.Fixture, capture: *f.Capture) !void {
    try fixture.send("add", &.{.{ .integer = 4 }}, capture);
    try fixture.host.vat.drive();
    try fixture.attached.advance();
    try fixture.host.vat.drive();
}

/// Commits for real and reports `unknown`, the outcome that fences the Store.
const UnknownCommit = struct {
    inner: *f.loam.Volatile,
    pub fn read(self: UnknownCommit, request: f.loam.core.Read) f.loam.core.ReadResult {
        return self.inner.read(request);
    }
    pub fn commit(self: UnknownCommit, batch: f.loam.core.Batch) f.loam.core.Outcome {
        std.debug.assert(self.inner.commit(batch) == .committed);
        return .unknown;
    }
    pub fn lookup(self: UnknownCommit, request: f.loam.core.NameLookup) f.loam.core.NameResult {
        return self.inner.lookup(request);
    }
    pub fn recover(self: UnknownCommit, batch: f.loam.core.Batch) !f.loam.core.Resolution {
        return self.inner.recover(batch);
    }
};

test "loam worker drive quiesces to the state the hand loop reaches" {
    var by_hand: f.Fixture = undefined;
    try by_hand.init(.{});
    defer by_hand.deinit();
    var by_worker: f.Fixture = undefined;
    try by_worker.init(.{});
    defer by_worker.deinit();
    var slots: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, by_worker.data.backend.readerCapacity());

    var hand_capture: f.Capture = .{};
    var worker_capture: f.Capture = .{};
    try by_hand.send("add", &.{.{ .integer = 4 }}, &hand_capture);
    try by_worker.send("add", &.{.{ .integer = 4 }}, &worker_capture);
    // Evict first so the call needs a read as well as a write.
    by_hand.data.store.evict();
    by_worker.data.store.evict();
    try handUntilQuiet(&by_hand);
    try driveUntilQuiet(&by_worker, &worker);

    try std.testing.expectEqual(@as(?i64, 4), worker_capture.value);
    try std.testing.expectEqual(hand_capture.value, worker_capture.value);
    try std.testing.expectEqualDeep(by_hand.data.store.metadata, by_worker.data.store.metadata);
    try std.testing.expectEqual(by_hand.attached.stats, by_worker.attached.stats);
    try std.testing.expect(by_worker.attached.stats.loads > 0);
    try std.testing.expectEqual(@as(usize, 0), worker.active);
}

test "loam worker refuses a second request when every slot is taken" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slots: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, fixture.data.backend.readerCapacity());
    var capture: f.Capture = .{};
    try queueAdd(&fixture, &capture);

    const slot = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expectError(error.Busy, worker.next(fixture.attached, .when_uncertain));
    try Worker.run(slot, &fixture.data.backend);
    try worker.complete(slot, fixture.attached);
    try worker.release(slot);
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expectEqual(@as(?i64, 4), capture.value);
}

test "loam worker admits reads up to the engine's readers and still offers the write" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slots: [2]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, 1);
    var capture: f.Capture = .{};
    fixture.data.store.evict();
    try queueAdd(&fixture, &capture);

    const read = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expect(read.request == .read);
    // A slot is free, but the one read the engine admits is taken.
    try std.testing.expectError(error.Busy, worker.next(fixture.attached, .when_uncertain));
    try Worker.run(read, &fixture.data.backend);
    try worker.complete(read, fixture.attached);
    // The read holds its reader until release, and the write it enabled
    // needs none, so the worker offers it once the call stages it.
    for (0..8) |_| {
        try fixture.host.vat.drive();
        try fixture.attached.advance();
        if (fixture.attached.writing != null) break;
    } else return error.DidNotStage;
    const write = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expect(write.request == .write);
    try worker.release(read);
    try Worker.run(write, &fixture.data.backend);
    try worker.complete(write, fixture.attached);
    try worker.release(write);
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expectEqual(@as(?i64, 4), capture.value);
    try std.testing.expectEqual(@as(usize, 0), worker.reading);
}

test "loam worker recovery excludes ordinary work in both directions" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slots: [2]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, fixture.data.backend.readerCapacity());
    var capture: f.Capture = .{};
    try queueAdd(&fixture, &capture);

    const write = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expect(write.request == .write);
    try std.testing.expectError(error.Busy, worker.next(fixture.attached, .forced));
    try Worker.run(write, UnknownCommit{ .inner = &fixture.data.backend });
    try worker.complete(write, fixture.attached);
    try std.testing.expect(fixture.data.store.phase == .uncertain);
    // The fenced write still holds a slot, so recovery waits for its release.
    try std.testing.expectError(error.Busy, worker.next(fixture.attached, .when_uncertain));
    try worker.release(write);

    const recovery = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expect(recovery.request == .recover);
    try std.testing.expectError(error.Busy, worker.next(fixture.attached, .when_uncertain));
    try Worker.run(recovery, &fixture.data.backend);
    try worker.complete(recovery, fixture.attached);
    try worker.release(recovery);
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expectEqual(@as(?i64, 4), capture.value);
}

test "loam worker refuses to complete a slot that has not run" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slots: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, fixture.data.backend.readerCapacity());
    var capture: f.Capture = .{};
    try queueAdd(&fixture, &capture);

    const slot = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expectError(error.WorkerNotRetired, worker.complete(slot, fixture.attached));
    try std.testing.expectError(error.Busy, worker.release(slot));
    try Worker.run(slot, &fixture.data.backend);
    try std.testing.expectError(error.StaleCompletion, Worker.run(slot, &fixture.data.backend));
    try worker.complete(slot, fixture.attached);
    try std.testing.expectError(error.StaleCompletion, worker.complete(slot, fixture.attached));
    try worker.release(slot);
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expectEqual(@as(?i64, 4), capture.value);
}

test "loam worker leaves a sibling attachment's uncertain write to its owner" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, &fixture.data.store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    var slots: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, fixture.data.backend.readerCapacity());
    var sibling_slots: [1]Worker.Slot = undefined;
    var sibling_worker: Worker = .init(&sibling_slots, fixture.data.backend.readerCapacity());
    var capture: f.Capture = .{};
    try queueAdd(&fixture, &capture);

    const write = (try worker.next(fixture.attached, .when_uncertain)).?;
    try Worker.run(write, UnknownCommit{ .inner = &fixture.data.backend });
    try worker.complete(write, fixture.attached);
    try worker.release(write);
    try std.testing.expect(fixture.data.store.phase == .uncertain);
    try std.testing.expect(!sibling.awaitsRecovery());
    // The sibling has no recovery batch of its own, so it takes none.
    try sibling_worker.drive(sibling, &fixture.data.backend);
    try std.testing.expectEqual(@as(usize, 0), sibling_worker.active);
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expect(fixture.data.store.phase == .idle);
    try std.testing.expectEqual(@as(?i64, 4), capture.value);
}

// Stands for the engine archive's compilation, whose error numbering is not this one's.
var engine_compilation: u8 = 0;

/// A read failure as another compilation's `run` writes it: the name, and an
/// ordinal that names `numbered_here` in this compilation.
fn foreignReadFailure(name: [*:0]const u8, numbered_here: anyerror) Worker.Carried {
    return .{ .read = .{ .failed = .{ .name_text = name, .compilation = &engine_compilation, .ordinal = @intFromError(numbered_here) } } };
}

test "loam worker lands another compilation's stale read by name and prepares again" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slots: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, fixture.data.backend.readerCapacity());
    var capture: f.Capture = .{};
    fixture.data.store.evict();
    try queueAdd(&fixture, &capture);

    const read = (try worker.next(fixture.attached, .when_uncertain)).?;
    try std.testing.expect(read.request == .read);
    // The engine's StaleCompletion has the ordinal this compilation gives Busy.
    read.result = foreignReadFailure("StaleCompletion", error.Busy);
    try worker.complete(read, fixture.attached);
    try worker.release(read);
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expectEqual(@as(?i64, 4), capture.value);
}

test "loam worker lands a carried name outside the storage contract as a storage failure" {
    var fixture: f.Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slots: [1]Worker.Slot = undefined;
    var worker: Worker = .init(&slots, fixture.data.backend.readerCapacity());
    var capture: f.Capture = .{};
    fixture.data.store.evict();
    try queueAdd(&fixture, &capture);

    const read = (try worker.next(fixture.attached, .when_uncertain)).?;
    read.result = foreignReadFailure("NotAStorageError", error.StaleCompletion);
    try worker.complete(read, fixture.attached);
    try worker.release(read);
    const failed = for (fixture.attached.operations) |*op| {
        if (op.phase == .failed) break op;
    } else return error.NoFailedOperation;
    try std.testing.expectEqual(@as(anyerror, error.StorageFailure), failed.failure);
    // The call that needed the record breaks with that failure.
    try driveUntilQuiet(&fixture, &worker);
    try std.testing.expect(capture.broken);
}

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
    try std.testing.expectError(error.StorageCapacity, owner.completeWrite(batch.ticket, .{ .unchanged = error.StorageCapacity }));
    // A step refused for room is tried again at half the size.
    try owner.advance();
    const smaller = (try owner.nextWrite()).?;
    try std.testing.expectEqual(@as(usize, 1), smaller.collection.?.work_limit);
    try std.testing.expectError(error.StorageCapacity, owner.completeWrite(smaller.ticket, .{ .unchanged = error.StorageCapacity }));
    try std.testing.expect(!owner.hasPendingWork());
    try std.testing.expect(!try owner.advanceProgress());
    // A refused write gave the smallest step no room, so it is not tried again.
    try refuseWrite(owner, store);
    try std.testing.expect(!owner.hasPendingWork());
    // Another attachment's commit can have made the room.
    const sibling = try f.hosting.Attachment.create(std.testing.allocator, &fixture.host, store, &f.behaviors, .{});
    defer sibling.destroy() catch unreachable;
    try store.begin();
    try store.putCopying(records.record(try store.allocateId(), "sibling"), null);
    _ = try sibling.submit();
    const other = (try sibling.nextWrite()).?;
    try sibling.completeWrite(other.ticket, fixture.data.backend.commit(other));
    try std.testing.expect(owner.hasPendingWork());
    try owner.advance();
    const retried = (try owner.nextWrite()).?;
    try std.testing.expectError(error.StorageCapacity, owner.completeWrite(retried.ticket, .{ .unchanged = error.StorageCapacity }));
    try std.testing.expect(!owner.hasPendingWork());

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

test "a collection step that fails for another cause is tried again after any write" {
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
    try std.testing.expect(owner.collection == null and store.collector == null);
    // The next collector restarts the unfinished cycle.
    try owner.collectAfter(0, 1, 1);
    try owner.advance();
    const again = (try owner.nextWrite()).?;
    try std.testing.expect(again.collection != null);
    try owner.completeWrite(again.ticket, fixture.data.backend.commit(again));
    try owner.collectStop();
    try std.testing.expect(owner.collection == null);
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
