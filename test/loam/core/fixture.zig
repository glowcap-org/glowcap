//! Shared inputs for Loam record and transaction tests.
const std = @import("std");
const loam = @import("glowcap").loam;
pub const core = loam.core;
pub const schemas = [_]core.Schema{.{ .id = 7, .version = 1, .max_payload = 256, .max_edges = 8 }};
pub const limits: core.Store.Limits = .{ .records = .{ .max_record_bytes = 1024, .max_edges = 8 }, .cache_slots = 2, .max_leases = 2, .resident_bytes = 2048, .max_changes = 8, .staging_bytes = 8192 };
pub const id: core.StoreId = @fromBackingInt(44);
pub const Fixture = struct {
    backend: loam.Volatile,
    store: core.Store,

    pub fn init(allocator: std.mem.Allocator) !Fixture {
        return initWith(allocator, limits);
    }

    pub fn initWith(allocator: std.mem.Allocator, store_limits: core.Store.Limits) !Fixture {
        var backend = try loam.Volatile.init(allocator, id, 1024 * 1024);
        errdefer backend.deinit();
        const meta = try backend.open();
        const store = try core.Store.init(allocator, meta, &schemas, store_limits);
        return .{ .backend = backend, .store = store };
    }

    pub fn deinit(self: *Fixture) void {
        self.store.deinit() catch unreachable;
        self.backend.close() catch unreachable;
        self.backend.deinit();
    }
};
pub fn record(object: core.ObjectId, payload: []const u8) core.Record {
    return .{ .id = object, .revision = 0, .schema = 7, .payload = payload };
}
pub fn commit(store: *core.Store, backend: anytype) !void {
    return finish(store, backend, try store.prepare());
}
pub fn collectionStep(store: *core.Store, backend: anytype, work: usize) !void {
    return finish(store, backend, try store.prepareCollection(work));
}
// Completion helper: bounded-step tests choose their own smaller work limits.
// Batch normal completion to avoid a durable transaction per two work units.
pub fn collect(store: *core.Store, backend: anytype) !void {
    for (0..4096) |_| {
        try collectionStep(store, backend, 64);
        if (store.metadata.collection.phase == .idle) return;
    }
    return error.CollectionDidNotFinish;
}
fn finish(store: *core.Store, backend: anytype, ticket: core.Ticket) !void {
    const outcome = backend.commit(try store.beginWrite(ticket));
    try store.completeWrite(ticket, outcome);
    switch (outcome) {
        .committed => {},
        .unchanged => |err| return err,
        .unknown => return error.OutcomeUnknown,
    }
}
pub fn load(store: *core.Store, backend: anytype, object: core.ObjectId) !core.Lease {
    return switch (try store.acquire(object)) {
        .ready => |lease| lease,
        .read => |read| blk: {
            try store.completeRead(read.ticket, backend.read(read));
            break :blk (try store.acquire(object)).ready;
        },
    };
}

/// A disk can shrink while a collection still has pages on loan.
pub fn checkShrinkingDisk(initial: core.size.Limits, borrowed: u64, extra: u64, reserve: u64) !void {
    const size = core.size;
    const used = initial.soft - 1 + borrowed;
    const wall = used + extra;
    var account = try size.Account.init(initial);
    account.observe(initial.soft - 1);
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
