//! A store sized larger than the disk beneath it, written until a commit is
//! refused. It prints what the writer is told, whether the store still reads,
//! and whether a write is taken once records are deleted.
const std = @import("std");
const w = @import("workload.zig");
const reporting = @import("report.zig");
const core = w.core;

const payload_bytes = 4096;
const schemas = [_]core.Schema{.{ .id = 1, .version = 1, .max_payload = payload_bytes, .max_edges = 0 }};
const payload: [payload_bytes]u8 = @splat('d');
/// Records each commit adds.
const batch = 64;
/// Commits that write records again once the store is full.
const rewrite_rounds = 64;

/// What a commit was told. An error held as a value, since one returned
/// through an error union would be the call's own failure.
const Told = union(enum) {
    taken,
    refused: anyerror,

    fn name(self: Told) []const u8 {
        return switch (self) {
            .taken => "taken",
            .refused => |err| @errorName(err),
        };
    }
};

/// A record the fill wrote and the revision a delete must name.
const Written = struct { id: core.ObjectId, revision: u64 };

const Engine = @import("tasks.zig").Engine;

/// Open `engine` at `dir` with `store_bytes` as its size.
fn open(comptime engine: Engine, dir: [:0]const u8, store_bytes: usize) !engine.Type() {
    const opening: core.Opening = .{ .id = @fromBackingInt(75), .mode = .create };
    return switch (engine) {
        .lmdb => engine.Type().open(dir, .{ .map_bytes = store_bytes, .opening = opening }),
        .sqlite => engine.Type().open(dir, .{ .capacity_bytes = store_bytes, .opening = opening }),
    };
}

fn Fill(comptime Db: type) type {
    return struct {
        const Self = @This();
        db: *Db,
        store: core.Store,

        /// Commit `batch` new records, or name why the engine left the store unchanged.
        fn add(self: *Self, ids: *std.ArrayList(Written), gpa: std.mem.Allocator) !Told {
            try self.store.begin();
            const first = ids.items.len;
            for (0..batch) |_| {
                const id = try self.store.allocateId();
                try ids.append(gpa, .{ .id = id, .revision = self.store.metadata.revision + 1 });
                try self.store.putCopying(.{ .id = id, .revision = 0, .schema = 1, .payload = &payload, .edges = &.{} }, null);
            }
            const told = try self.finish();
            if (told != .taken) ids.shrinkRetainingCapacity(first);
            return told;
        }

        /// Delete the last `count` records in one commit.
        fn drop(self: *Self, ids: *std.ArrayList(Written), count: usize) !Told {
            try self.store.begin();
            for (ids.items[ids.items.len - count ..]) |written| try self.store.remove(written.id, written.revision);
            const told = try self.finish();
            if (told == .taken) ids.shrinkRetainingCapacity(ids.items.len - count);
            return told;
        }

        /// Write the last `count` records again in one commit. Each takes a
        /// new page and frees the one it had, which the engine cannot use
        /// again until a later commit.
        fn rewrite(self: *Self, ids: *std.ArrayList(Written), count: usize) !Told {
            try self.store.begin();
            const last = ids.items[ids.items.len - count ..];
            for (last) |written| {
                try self.store.putCopying(.{ .id = written.id, .revision = 0, .schema = 1, .payload = &payload, .edges = &.{} }, written.revision);
            }
            const told = try self.finish();
            if (told == .taken) for (last) |*written| {
                written.revision = self.store.metadata.revision;
            };
            return told;
        }

        /// Read one record from the engine.
        fn read(self: *Self, id: core.ObjectId) !void {
            const lease = switch (try self.store.acquire(id)) {
                .ready => |lease| lease,
                .read => |request| blk: {
                    try self.store.completeRead(request.ticket, self.db.read(request));
                    break :blk (try self.store.acquire(id)).ready;
                },
            };
            try self.store.release(lease);
        }

        fn finish(self: *Self) !Told {
            const ticket = try self.store.prepare();
            const outcome = self.db.commit(try self.store.beginWrite(ticket));
            try self.store.completeWrite(ticket, outcome);
            return switch (outcome) {
                .committed => .taken,
                .unchanged => |err| .{ .refused = err },
                .unknown => error.OutcomeUnknown,
            };
        }
    };
}

/// Fill a store of `store_bytes` at `dir` until a commit is refused.
pub fn run(comptime engine: Engine, init: std.process.Init, report: *std.ArrayList(u8), dir: [:0]const u8, store_bytes: usize) !void {
    const gpa = init.gpa;
    var db = try open(engine, dir, store_bytes);
    defer db.close() catch unreachable;
    var fill: Fill(engine.Type()) = .{ .db = &db, .store = try core.Store.init(gpa, db.metadata, &schemas, .{
        .records = .{ .max_record_bytes = 2 * payload_bytes, .max_edges = 0 },
        .cache_slots = 2,
        .max_leases = 2,
        .resident_bytes = 4 * payload_bytes,
        .max_changes = 1 << 17,
        .staging_bytes = 1 << 30,
        .max_retentions = 8,
        .max_collection_roots = 8,
    }) };
    defer fill.store.deinit() catch unreachable;

    var ids: std.ArrayList(Written) = .empty;
    defer ids.deinit(gpa);
    const refused = while (true) {
        const told = try fill.add(&ids, gpa);
        if (told != .taken) break told;
    };
    try reporting.emit(gpa, report, "disk_fill engine={t} store_bytes={d} records={d} record_bytes={d} refused={s} refused_for_room={d}\n", .{
        engine, store_bytes, ids.items.len, payload_bytes, refused.name(), fill.store.refused_for_room,
    });
    if (ids.items.len == 0) return error.NothingWritten;

    // The store still reads what it took.
    try fill.read(ids.items[0].id);
    const again = try fill.add(&ids, gpa);
    // Rewrites grow the file though the store holds no more. Each is taken
    // or refused whole, and none may leave the engine unsure.
    // One commit that writes every record again is more than the disk has
    // room for, and is refused whole.
    const whole = try fill.rewrite(&ids, ids.items.len);
    try reporting.emit(gpa, report, "disk_fill rewrite_all={s}\n", .{whole.name()});
    var rewrites: usize = 0;
    var rewrites_refused: usize = 0;
    for (0..rewrite_rounds) |_| {
        if (ids.items.len < 8 * batch) break;
        switch (try fill.rewrite(&ids, 8 * batch)) {
            .taken => rewrites += 1,
            .refused => rewrites_refused += 1,
        }
    }
    // Enough deletes to bring the store back under the size adds stop at.
    var dropped: Told = .taken;
    for (0..64) |_| {
        if (dropped != .taken or ids.items.len < batch) break;
        dropped = try fill.drop(&ids, batch);
    }
    const after = try fill.add(&ids, gpa);
    try reporting.emit(gpa, report, "disk_fill reads=ok add_again={s} rewrites_taken={d} rewrites_refused={d} delete={s} add_after_delete={s}\n", .{
        again.name(), rewrites, rewrites_refused, dropped.name(), after.name(),
    });
}
