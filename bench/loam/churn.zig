//! Reuse one delegation slot and one live parent. Every cycle retires
//! the temporary child and drops its last local handle before collection.
const std = @import("std");
const access = @import("glowcap").loam.access;
const setup = @import("managed_setup.zig");
const Engine = @import("disk.zig").Engine;
const r = @import("report.zig");

fn removeLeaf(work: anytype, leaf: access.core.ResourceId) !void {
    var view: access.storage.Read = undefined;
    try view.init(work.allocator, &work.store, work.owner, 6, null);
    defer view.deinit() catch unreachable;
    try setup.pump(work, &view);
    var edit = for (0..128) |_| {
        const change = access.storage.ResourceChange.init(&view, leaf, .delete_leaf) catch |err| {
            if (err != error.RecordUnloaded) return err;
            try setup.pump(work, &view);
            continue;
        };
        break change;
    } else return error.NoProgress;
    defer edit.deinit() catch unreachable;
    try setup.pump(work, &edit);
    try work.store.begin();
    if (!try edit.stage()) return error.LeafSurvived;
    try work.finish(try work.store.prepare());
}

fn sweep(work: anytype, sequence: *u64) !void {
    for (0..128) |i| {
        const op = try access.storage.Maintenance.init(work.allocator, &work.store, work.owner, if (i == 0) .sweep else .step, sequence.*, 4);
        defer op.deinit() catch unreachable;
        try setup.pump(work, op);
        const result = try op.result();
        try work.store.begin();
        if (try op.stage(null)) try work.finish(try work.store.prepare()) else try work.store.abort();
        sequence.* = result.sequence;
        if (result.phase == .idle) return;
    }
    return error.NoProgress;
}

fn cycle(work: anytype, caps: *access.storage.Capabilities, sequence: *u64) !struct { commits: usize, history: usize } {
    const leaf = try setup.resource(work, work.root);
    const terms: access.core.Terms = .{ .scope = .{ .object = leaf }, .policy = try work.policy.value(&.{@fromBackingInt(1)}, &.{}) };
    const child = try setup.issue(work, .{ .derive = .{ .parent = work.parent, .request = .{ .ceiling = terms, .configured = terms } } });
    {
        const descriptor = try setup.useDescriptor(work, caps, child, .reachable);
        const lease = try work.load(descriptor);
        defer work.store.release(lease) catch unreachable;
        const use = try caps.restoreUse(lease);
        use.release();
    }
    work.store.evict();
    try removeLeaf(work, leaf);
    _ = try setup.issue(work, .{ .revoke = child });
    const before = work.writes;
    try sweep(work, sequence);
    try @import("managed_retirement.zig").collect(work);
    // The owner remembers removed slots with a floor. No list of deleted
    // children should grow alongside the live parent.
    const history = blk: {
        var view: access.storage.Read = undefined;
        try view.init(work.allocator, &work.store, work.owner, 4, null);
        defer view.deinit() catch unreachable;
        view.history_requested = true;
        try setup.pump(work, &view);
        if (view.header.next_grant != @as(u64, child.slot) + 1 or view.header.next_resource != @as(u64, leaf.slot) + 1) return error.IdentityFloor;
        break :blk view.history.count;
    };
    work.store.evict();
    return .{ .commits = work.writes - before, .history = history };
}

pub fn run(comptime engine: Engine, init: std.process.Init, report: *std.ArrayList(u8), work: anytype, bytes: *@import("alloc_metrics").PeakBytesAllocator, smoke: bool) !void {
    var caps = try access.storage.Capabilities.init(work.allocator, &work.store, .{});
    defer caps.deinit() catch unreachable;
    var sequence: u64 = 0;
    var steady: ?u64 = null;
    const cycles: usize = if (smoke) 2 else 32;
    for (1..cycles + 1) |i| {
        bytes.peak = bytes.liveBytes();
        const steps = try cycle(work, &caps, &sequence);
        const meta = work.store.metadata;
        // A short run still fills the journal. Compare everything else
        // against cycle one, even in the two-cycle smoke workload.
        const retained = try std.math.sub(u64, meta.objects, steps.history);
        if (steady) |count| {
            if (retained != count) return error.RetainedChild;
        } else steady = retained;
        const stat = try work.db.inspect();
        const file = if (engine == .lmdb) stat.high_water_bytes else stat.file_bytes;
        const wal = try engine.walBytes(work.dir);
        const detail = if (engine == .lmdb) stat.tree_pages * stat.page_bytes else stat.free_bytes;
        const field = if (engine == .lmdb) "tree_bytes" else "free_bytes";
        try r.emit(init.gpa, report, "churn engine={s} cycle={d} cleanup_commits={d} history_batches={d} records={d} record_bytes={d} heap_bytes={d} peak_bytes={d} file_bytes={d} {s}={d} wal_bytes={d}\n", .{
            @tagName(engine), i, steps.commits, steps.history, meta.objects, meta.record_bytes, bytes.liveBytes(), bytes.peak, file, field, detail, wal,
        });
    }
}
