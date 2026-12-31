//! What a store's size limit costs a writer: one commit that adds a record
//! while the store has room, and one refused for room at the soft limit. The
//! in-memory engine holds both, so the numbers are the limit's own work and
//! no disk.
const std = @import("std");
const glowcap = @import("glowcap");
const profile = @import("support/profile.zig");
const nowNs = @import("support/clock.zig").nowNs;
const core = glowcap.loam.core;

const payload_bytes = 1024;
const schemas = [_]core.Schema{.{ .id = 1, .version = 1, .max_payload = payload_bytes, .max_edges = 0 }};
const payload: [payload_bytes]u8 = @splat('x');

pub const Cost = struct {
    /// Nanoseconds for a commit that adds one record with room.
    room_ns: f64,
    /// Nanoseconds for the same commit refused at the soft limit.
    refused_ns: f64,
};

const Fixture = struct {
    engine: glowcap.loam.Volatile,
    store: core.Store,

    fn init(self: *Fixture, gpa: std.mem.Allocator, capacity: u64) !void {
        self.engine = try .init(gpa, @fromBackingInt(77), capacity);
        errdefer self.engine.deinit();
        self.store = try .init(gpa, try self.engine.open(), &schemas, .{
            .records = .{ .max_record_bytes = 2 * payload_bytes, .max_edges = 0 },
            .cache_slots = 2,
            .max_leases = 2,
            .resident_bytes = 4 * payload_bytes,
            .max_retentions = 8,
            .max_collection_roots = 8,
        });
    }

    fn deinit(self: *Fixture) void {
        self.store.deinit() catch unreachable;
        self.engine.deinit();
    }

    /// Commit one new record. Returns whether the engine took it.
    fn add(self: *Fixture) !bool {
        try self.store.begin();
        try self.store.putCopying(.{ .id = try self.store.allocateId(), .revision = 0, .schema = 1, .payload = &payload, .rooted = true, .edges = &.{} }, null);
        const ticket = try self.store.prepare();
        const outcome = self.engine.commit(try self.store.beginWrite(ticket));
        try self.store.completeWrite(ticket, outcome);
        return switch (outcome) {
            .committed => true,
            .unchanged => |err| if (err == error.StorageCapacity) false else return err,
            .unknown => error.CommitUnknown,
        };
    }
};

pub fn measure(io: std.Io, gpa: std.mem.Allocator, count: usize) !Cost {
    var roomy: Fixture = undefined;
    try roomy.init(gpa, 16 * count * payload_bytes + (1 << 20));
    defer roomy.deinit();
    profile.begin();
    var start = nowNs(io);
    for (0..count) |_| if (!try roomy.add()) return error.RoomyStoreRefused;
    const room_ns = @as(f64, @floatFromInt(nowNs(io) - start)) / @as(f64, @floatFromInt(count));
    profile.end("commit_room");

    var full: Fixture = undefined;
    try full.init(gpa, 1 << 20);
    defer full.deinit();
    while (try full.add()) {}
    const refused_before = full.store.refused_for_room;
    profile.begin();
    start = nowNs(io);
    for (0..count) |_| if (try full.add()) return error.FullStoreTookAnAdd;
    const refused_ns = @as(f64, @floatFromInt(nowNs(io) - start)) / @as(f64, @floatFromInt(count));
    profile.end("commit_refused");
    if (full.store.refused_for_room - refused_before != count) return error.RefusalsNotCounted;
    return .{ .room_ns = room_ns, .refused_ns = refused_ns };
}
