//! Store configuration checked before a backend is claimed.
const std = @import("std");
const records = @import("loam_records");
const residency = @import("residency.zig");

pub const Limits = struct {
    records: records.Limits = .{},
    cache_slots: usize = 64,
    /// Records a walk may start reading before it needs them. Each holds a
    /// cache slot and its record's bytes until demand pins it, so the
    /// slots and budget must cover demand plus this depth.
    read_ahead: usize = 8,
    max_leases: usize = 128,
    resident_bytes: usize = 4 * 1024 * 1024,
    max_changes: usize = 64,
    staging_bytes: usize = 4 * 1024 * 1024,
    max_retentions: usize = 128,
    max_collection_roots: usize = 4096,

    /// The most roots the batch that begins a trace can capture: every
    /// retention, and every cached record with its strong edges. A
    /// `max_collection_roots` below this can refuse that batch.
    pub fn captureRoots(limits: Limits) error{InvalidLimits}!usize {
        const edges = std.math.add(usize, limits.records.max_edges, 1) catch return error.InvalidLimits;
        const cached = std.math.mul(usize, limits.cache_slots, edges) catch return error.InvalidLimits;
        return std.math.add(usize, limits.max_retentions, cached) catch error.InvalidLimits;
    }

    /// These limits with a work list that takes the batch that begins a
    /// trace and `window` more roots for readers that arrive while the
    /// trace runs. The list grows only as it is used.
    pub fn withCollectionWindow(limits: Limits, window: usize) error{InvalidLimits}!Limits {
        var sized = limits;
        sized.max_collection_roots = std.math.add(usize, try limits.captureRoots(), window) catch return error.InvalidLimits;
        return sized;
    }
};

/// Validate a Store configuration without opening or claiming a backend.
pub fn validateConfiguration(schemas: []const records.Schema, limits: Limits) !void {
    if (limits.max_changes == 0 or schemas.len == 0) return error.InvalidLimits;
    for (schemas, 0..) |schema, i| {
        if (schema.version == 0) return error.UnsupportedSchema;
        for (schemas[0..i]) |prior| if (prior.id == schema.id and prior.version == schema.version) return error.DuplicateSchema;
    }
    try residency.Cache.validateLimits(limits.cache_slots, limits.max_leases, limits.resident_bytes, limits.records);
}
