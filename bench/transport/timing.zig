//! Latency distributions for calls and fresh session lifetimes.
const std = @import("std");
const percentile = @import("../support/percentile.zig");

/// Nanoseconds per opening. Ready spans both connect and fetch.
pub const Stages = struct { connect: u64, fetch: u64, close: u64, ready: u64 };

pub fn statistics(samples: []u64) struct { u64, u64, f64 } {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const n = samples.len;
    var sum: u128 = 0;
    for (samples) |s| sum += s;
    const mean_ns: f64 = @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(n));
    const p50 = percentile.of(u64, samples, 0.50);
    const p99 = percentile.of(u64, samples, 0.99);
    return .{ p50, p99, mean_ns };
}

fn reportStage(transport: []const u8, stage: []const u8, warmup: usize, samples: []u64) void {
    const p50, const p99, const mean_ns = statistics(samples);
    std.debug.print("session-stage transport={s} stage={s} samples={d} warmup={d} p50_ns={d} p99_ns={d} mean_ns={d:.0}\n", .{ transport, stage, samples.len, warmup, p50, p99, mean_ns });
}

/// Validate before sorting. Once totals are reported, reuse their storage
/// for each distribution rather than allocating four more sample arrays.
pub fn reportOpening(transport: []const u8, warmup: usize, samples: []u64, stages: []const Stages) !void {
    for (stages, samples) |stage, total| {
        if (@as(u128, stage.connect) + stage.fetch != stage.ready or @as(u128, stage.ready) + stage.close != total)
            return error.InconsistentSessionTiming;
    }
    reportStage(transport, "total", warmup, samples);
    inline for (@typeInfo(Stages).@"struct".field_names) |field| {
        for (samples, stages) |*sample, stage| sample.* = @field(stage, field);
        reportStage(transport, field, warmup, samples);
    }
}
