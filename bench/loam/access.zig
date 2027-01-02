//! CPU time of one in-memory grant check. Count source reads on a separate
//! pass so instrumentation never sits inside a timed policy evaluation.
const std = @import("std");
const core = @import("glowcap").loam.access.core;
const metrics = @import("alloc_metrics");
const report = @import("report.zig");

const read: core.Policy.Key = @fromBackingInt(1);
const kind: core.KindId = @fromBackingInt(1);
const descriptor: core.Policy.Descriptor = .{ .id = @fromBackingInt(1), .permissions = &.{read} };
const requirement: core.Policy.Requirement = .{ .permissions = &.{read} };
const sample_count = 128;
const depths = [_]u16{ 1, 8, core.max_depth };

const Walk = struct {
    grants: core.GrantView,
    resources: core.ResourceView,
    counts: *Counts,

    const Counts = struct { grants: usize = 0, resources: usize = 0 };

    fn grant(ctx: *const anyopaque, id: core.GrantId) core.GrantView.SourceError!core.GrantView.Reply {
        const self: *const Walk = @ptrCast(@alignCast(ctx));
        self.counts.grants += 1;
        return self.grants.source.lend(self.grants.source.context, id);
    }

    fn resource(ctx: *const anyopaque, id: core.ResourceId) core.ResourceView.SourceError!core.ResourceView.Reply {
        const self: *const Walk = @ptrCast(@alignCast(ctx));
        self.counts.resources += 1;
        return self.resources.read_record(self.resources.context, id);
    }

    fn check(self: *Walk, ledger: *const core.GrantLedger, id: core.GrantId, target: core.ResourceId) !void {
        // Ledger loans are stable. Keep both real record providers and
        // their revision checks in the counted walk.
        var grants = core.GrantView.init(self.grants.version, self.grants.max_depth, .{ .context = self, .lend = grant });
        var resources = core.ResourceView.init(self.resources.version, self.resources.max_depth, self, resource);
        try grants.require(&resources, &ledger.policy, id, target, requirement);
    }
};

fn measure(init: std.process.Init, out: *std.ArrayList(u8), graph: *core.Graph, scope: core.Scope, target: core.ResourceId, resource_depth: u16, allocator: *metrics.CountingAllocator, smoke: bool) !void {
    var ledger = try core.GrantLedger.init(allocator.allocator(), graph, descriptor, .{ .capacity = core.max_depth + 1 });
    defer ledger.deinit() catch unreachable;
    const terms = core.Terms{ .scope = scope, .policy = try ledger.policy.value(&.{read}, &.{}) };
    var issue = core.GrantLedger.Issue{ .ceiling = terms, .configured = terms, .delegation_depth = core.max_depth };
    var id = (try ledger.issueRootCopying(ledger.version(), issue)).grant;
    for (1..core.max_depth + 1) |depth| {
        issue.delegation_depth -= 1;
        id = (try ledger.deriveCopying(ledger.version(), id, issue)).grant;
        if (std.mem.findScalar(u16, &depths, @intCast(depth)) == null) continue;

        var counts: Walk.Counts = .{};
        var walk = Walk{ .grants = ledger.readView(), .resources = graph.readView(), .counts = &counts };
        try walk.check(&ledger, id, target);
        const budget = switch (scope) {
            .object => @as(usize, 1),
            .owned_subtree => @as(usize, resource_depth) + 3,
            .objects => |ids| 1 + (depth + 1) * ids.len,
        };
        if (counts.resources > budget or counts.grants > 2 * (depth + 1)) return error.RepeatedAccessWalk;
        const before = allocator.allocs;
        var samples: report.Samples(sample_count) = .{};
        const iterations: usize = if (smoke) 1 else sample_count;
        for (0..iterations) |_| {
            const start = std.Io.Clock.now(.cpu_thread, init.io);
            try ledger.require(id, target, requirement);
            const end = std.Io.Clock.now(.cpu_thread, init.io);
            samples.add(@intCast(end.nanoseconds - start.nanoseconds));
        }
        if (allocator.allocs != before) return error.WarmReadAllocated;
        const times = samples.summarize();
        try report.emit(init.gpa, out, "access scope={s} grant_depth={d} resource_depth={d} grant_reads={d} resource_reads={d} allocations=0 samples={d} cpu_p50_ns={d} cpu_p95_ns={d} cpu_p99_ns={d}\n", .{
            @tagName(scope), depth, resource_depth, counts.grants, counts.resources, iterations, times.p50_ns, times.p95_ns, times.p99_ns,
        });
    }
}

// Time the policy algebra separately. A batch amortizes the clock read
// and keeps the result observable even for an unconstrained permission.
fn intersection(init: std.process.Init, out: *std.ArrayList(u8), policy: *const core.Policy) !void {
    const allowed = try policy.value(&.{read}, &.{});
    const denied = try policy.value(&.{}, &.{});
    var samples: report.Samples(sample_count) = .{};
    const batch = 128;
    for (0..sample_count) |_| {
        var value = allowed;
        const start = std.Io.Clock.now(.cpu_thread, init.io);
        for (0..batch) |i| {
            value = try policy.intersect(value, if (i == batch - 1) denied else allowed);
            std.mem.doNotOptimizeAway(&value);
        }
        const end = std.Io.Clock.now(.cpu_thread, init.io);
        if (value.permissions != 0) return error.WrongIntersection;
        samples.add(@intCast(@divTrunc(end.nanoseconds - start.nanoseconds, batch)));
    }
    const times = samples.summarize();
    try report.emit(init.gpa, out, "access_intersection batch={d} permissions=1 constraints=0 cpu_p50_ns={d} cpu_p95_ns={d} cpu_p99_ns={d}\n", .{ batch, times.p50_ns, times.p95_ns, times.p99_ns });
}

pub fn run(init: std.process.Init, out: *std.ArrayList(u8), smoke: bool) !void {
    var allocator = metrics.CountingAllocator{ .backing = init.gpa };
    const policy = try core.Policy.init(descriptor);
    if (!smoke) try intersection(init, out, &policy);
    for (depths) |depth| {
        var graph = try core.Graph.init(allocator.allocator(), @fromBackingInt(1), .{ .capacity = core.max_scope_objects });
        defer graph.deinit() catch unreachable;
        var ids: [core.max_scope_objects]core.ResourceId = undefined;
        for (&ids, 0..) |*id, i| {
            id.* = try graph.create(graph.revision(), &policy, kind, if (i == 0) null else ids[@min(i, depth) - 1]);
        }
        const target = ids[ids.len - 1];
        for ([_]core.Scope{ .{ .object = target }, .{ .owned_subtree = ids[0] }, .{ .objects = &ids } }) |scope|
            try measure(init, out, &graph, scope, target, depth, &allocator, smoke);
    }
}
