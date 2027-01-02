//! Two record-backed readers on one Host. Only one shares the grant writer's Store.
const std = @import("std");
const loam = @import("glowcap").loam;
const core = loam.access.core;
const w = @import("workload.zig");
const setup = @import("managed_setup.zig");
const executor = @import("executor.zig");
const Engine = @import("tasks.zig").Engine;
const r = @import("report.zig");
const metrics = @import("alloc_metrics");
const schemas = loam.access.records.profile.schemas ++ w.schemas;
const key: core.Policy.Key = @fromBackingInt(1);
const held_turns = 8;

fn Reader(comptime engine: Engine) type {
    return struct {
        const Self = @This();
        const sqlite = @import("loam_sqlite");
        pub fn walBytes(self: *Self) !usize {
            if (engine != .sqlite) return 0;
            return try self.db.lock.fileBytes(sqlite.file_name ++ "-wal") orelse 0;
        }

        allocator: std.mem.Allocator,
        host: *w.driver.Host,
        db: *engine.Type(),
        store: w.core.Store,
        attachment: *w.hosting.Attachment = undefined,
        cap: w.driver.Capability = undefined,
        object: w.core.ObjectId = undefined,
        owner: w.core.ObjectId = undefined,
        root: core.ResourceId = undefined,
        parent: core.GrantId = undefined,
        policy: core.Policy,
        reads: usize = 0,
        writes: usize = 0,
        lookups: usize = 0,
        pub const finish = executor.finish;
        pub const load = executor.load;

        fn init(self: *Self, allocator: std.mem.Allocator, host: *w.driver.Host, db: *engine.Type()) !void {
            self.* = .{
                .allocator = allocator,
                .host = host,
                .db = db,
                .policy = try core.Policy.init(.{ .id = @fromBackingInt(1), .permissions = &.{key} }),
                .store = try w.core.Store.init(allocator, db.metadata, &schemas, @import("grants.zig").limits),
            };
            errdefer self.store.deinit() catch unreachable;
            try self.store.begin();
            self.owner = try loam.access.storage.stage.createOwner(&self.store, @fromBackingInt(1), self.policy, .{ .max_grant_children = 1 });
            self.object = try self.store.allocateId();
            try self.store.putCopying(.{ .id = self.object, .rooted = true, .revision = 0, .schema = 1, .payload = &@as([128]u8, @splat(0)) }, null);
            try self.finish(try self.store.prepare());
            self.root = try setup.resource(self, null);
            const terms: core.Terms = .{ .scope = .{ .owned_subtree = self.root }, .policy = try self.policy.value(&.{key}, &.{}) };
            self.parent = try setup.issue(self, .{ .issue_root = .{ .ceiling = terms, .configured = terms, .delegation_depth = 1 } });
            self.attachment = try w.hosting.Attachment.create(allocator, host, &self.store, &w.behaviors, .{ .max_calls = 4, .call_bytes = 4096, .pending_bytes = 16384 });
            errdefer self.attachment.destroy() catch unreachable;
            const lease = try self.load(self.object);
            defer self.store.release(lease) catch unreachable;
            self.cap = try self.attachment.restore(lease);
        }

        fn deinit(self: *Self) void {
            self.host.releaseCapability(self.cap, 1) catch unreachable;
            self.attachment.destroy() catch unreachable;
            self.store.deinit() catch unreachable;
        }

        fn send(self: *Self, answer: *w.Answer) !void {
            _ = try self.host.vat.sendObservedFromIngress(.local, self.host.localActorFor(self.cap).?, .{ .verb = "read" }, .{ .ctx = answer, .func = w.Answer.receive });
        }
    };
}

const Mode = enum { idle, shared, independent };
const Result = struct {
    latency: r.Samples = .{},
    longest_turn_ns: u64 = 0,
    peak_queue: usize = 0,
    drain_turns: usize = 0,
    early: usize = 0,
    reads: usize = 0,
    busy: usize = 0,
    threshold_commit_ns: ?u64 = null,
};

fn trial(comptime engine: Engine, io: std.Io, writer: *Reader(engine), reader: *Reader(engine), mode: Mode, cold: bool, round: usize, result: *Result) !void {
    if (cold) reader.store.evict() else {
        const lease = try reader.load(reader.object);
        try reader.store.release(lease);
    }
    const batch = if (mode == .idle) null else blk: {
        _ = try setup.stageGrant(writer, if (round % 2 == 0) .{ .pause = writer.parent } else .{ .resume_access = writer.parent });
        _ = try writer.attachment.submit();
        break :blk (try writer.attachment.nextWrite()).?;
    };
    const threshold = @import("loam_sqlite").first_checkpoint_bytes;
    const watch_log = batch != null and engine == .sqlite and try writer.walBytes() < threshold;
    var commit_ns: u64 = 0;
    const before = reader.reads;
    var answer: w.Answer = .{};
    const start = r.now(io);
    try reader.send(&answer);
    var answered = false;
    for (0..128) |turn| {
        if (turn == held_turns) {
            if (batch) |write| {
                const commit_start = r.now(io);
                const outcome = writer.db.commit(write);
                commit_ns = r.elapsed(io, commit_start);
                try writer.attachment.completeWrite(write.ticket, outcome);
            }
        }
        const turn_start = r.now(io);
        _ = try reader.host.vat.driveIngressBudgeted(.local, 128);
        result.peak_queue = @max(result.peak_queue, reader.attachment.pending_bytes);
        try executor.service(reader);
        if (!answered) result.longest_turn_ns = @max(result.longest_turn_ns, r.elapsed(io, turn_start));
        if (!answered and (answer.value != null or answer.failed)) {
            result.latency.add(r.elapsed(io, start));
            const held: usize = if (batch != null) held_turns else 0;
            result.drain_turns = @max(result.drain_turns, (turn + 1) -| held);
            answered = true;
            if (answer.failed) {
                if (!std.mem.eql(u8, answer.reason[0..answer.reason_len], "CallCapacity")) return error.UnexpectedReadFailure;
                result.busy += 1;
            } else if (try answer.require() != 0) return error.WrongRead;
            if (turn < held_turns) result.early += 1;
        }
        if (answered and (batch == null or turn >= held_turns) and !reader.attachment.hasPendingWork()) {
            result.reads += reader.reads - before;
            if (watch_log and try writer.walBytes() >= threshold) result.threshold_commit_ns = commit_ns;
            return;
        }
    }
    return error.NoProgress;
}

fn runOn(comptime engine: Engine, init: std.process.Init, report: *std.ArrayList(u8), smoke: bool) !void {
    const samples: usize = if (smoke) 2 else 64;
    const cwd = std.Io.Dir.cwd();
    const path = try init.gpa.printSentinel("zig-out/loam-load-{d}", .{r.now(init.io)}, 0);
    defer init.gpa.free(path);
    try cwd.createDir(init.io, path, .default_dir);
    defer cwd.deleteTree(init.io, path) catch unreachable;
    const other = try init.gpa.printSentinel("{s}/other", .{path}, 0);
    defer init.gpa.free(other);
    try cwd.createDir(init.io, other, .default_dir);
    var host = try w.driver.Host.init(init.gpa, @splat(73), @splat(74), w.driver.Host.Options.init(.unchecked, 4096));
    defer host.deinit();
    var a = try engine.Type().open(path, .{ .opening = .{ .id = @fromBackingInt(76), .mode = .create } });
    defer a.close() catch unreachable;
    var b = try engine.Type().open(other, .{ .opening = .{ .id = @fromBackingInt(77), .mode = .create } });
    defer b.close() catch unreachable;
    var bytes: metrics.PeakBytesAllocator = .{ .backing = init.gpa };
    var writer: Reader(engine) = undefined;
    try writer.init(bytes.allocator(), &host, &a);
    defer writer.deinit();
    var independent: Reader(engine) = undefined;
    var other_bytes: metrics.PeakBytesAllocator = .{ .backing = init.gpa };
    try independent.init(other_bytes.allocator(), &host, &b);
    defer independent.deinit();
    for ([_]bool{ false, true }) |cold| {
        for (std.enums.values(Mode)) |mode| {
            var result: Result = .{};
            const reader = if (mode == .independent) &independent else &writer;
            for (0..samples) |i| try trial(engine, init.io, &writer, reader, mode, cold, i, &result);
            if (result.busy != 0 or (mode != .shared and result.early != samples)) return error.ReaderStalled;
            if (result.reads != (if (cold) samples else 0)) return error.UnexpectedReadCount;
            if (result.threshold_commit_ns) |elapsed| try r.emit(init.gpa, report, "sqlite first_checkpoint_commit_ns={d} mode={s} cold={}\n", .{ elapsed, @tagName(mode), cold });
            const t = result.latency.summarize();
            try r.emit(init.gpa, report, "reader engine={s} mode={s} cold={} samples={d} reads={d} early={d} busy={d} queue_bytes={d} drain_turns={d} longest_turn_ns={d} p50_ns={d} p95_ns={d}\n", .{ @tagName(engine), @tagName(mode), cold, samples, result.reads, result.early, result.busy, result.peak_queue, result.drain_turns, result.longest_turn_ns, t.p50_ns, t.p95_ns });
        }
    }
    try @import("churn.zig").run(engine, init, report, &writer, &bytes, smoke);
}

pub fn run(init: std.process.Init, report: *std.ArrayList(u8), engines: []const Engine, smoke: bool) !void {
    for (engines) |engine| switch (engine) {
        inline else => |known| try runOn(known, init, report, smoke),
    };
}
