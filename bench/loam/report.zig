//! Shared latency samples and report rendering for the Loam workloads.
const std = @import("std");
const percentile = @import("../support/percentile.zig");

pub fn Samples(comptime capacity: usize) type {
    return struct {
        values: [capacity]u64 = undefined,
        count: usize = 0,
        pub fn add(self: *@This(), ns: u64) void {
            self.values[self.count] = ns;
            self.count += 1;
        }
        pub fn items(self: *@This()) []u64 {
            return self.values[0..self.count];
        }
        pub fn summarize(self: *@This()) Distribution {
            return distribution(self.items());
        }
    };
}

pub fn distribution(sorted: []u64) Distribution {
    std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
    return .{ .p50_ns = percentile.of(u64, sorted, 0.50), .p95_ns = percentile.of(u64, sorted, 0.95), .p99_ns = percentile.of(u64, sorted, 0.99) };
}
pub const Distribution = struct { p50_ns: u64, p95_ns: u64, p99_ns: u64 };
pub const Row = struct {
    phase: []const u8,
    conversations: usize,
    message_bytes: usize,
    operations: usize,
    reads: u64,
    writes: u64,
    elapsed_ns: u64,
    latency: Distribution,
};

pub const now = @import("../support/clock.zig").nowNs;
pub fn elapsed(io: std.Io, start: i128) u64 {
    return @intCast(@max(0, now(io) - start));
}
pub fn emit(gpa: std.mem.Allocator, report: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const start = report.items.len;
    try report.print(gpa, fmt, args);
    std.debug.print("{s}", .{report.items[start..]});
}
pub fn row(gpa: std.mem.Allocator, report: *std.ArrayList(u8), value: Row) !void {
    try emit(gpa, report, "{s} conversations={d} message_bytes={d} ops={d} reads={d} writes={d} elapsed_ns={d} p50_ns={d} p99_ns={d}\n", .{
        value.phase, value.conversations, value.message_bytes, value.operations, value.reads, value.writes, value.elapsed_ns, value.latency.p50_ns, value.latency.p99_ns,
    });
}
