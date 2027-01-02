//! Keep the grant population and history length fixed. Only the split
//! between the two parents changes. No receiver runs during a mutation.
const std = @import("std");
const loam = @import("glowcap").loam;
const access = loam.access;
const core = access.core;
const observers = @import("managed_observation.zig");
const setup = @import("managed_setup.zig");
const managed = @import("managed.zig");
const Engine = @import("tasks.zig").Engine;
const r = @import("report.zig");

pub const limits: loam.core.Store.Limits = .{
    .records = .{ .max_record_bytes = 64 * 1024, .max_edges = managed.max_record_edges },
    .cache_slots = managed.cache_slots,
    .max_leases = managed.record_capacity + 2,
    .resident_bytes = managed.cache_slots * 64 * 1024,
    .max_retentions = 64,
    .max_changes = 32,
    .staging_bytes = 256 * 1024,
};
const read: core.Policy.Key = @fromBackingInt(1);
const edit: core.Policy.Key = @fromBackingInt(2);
const population = 64;
const splits = [_]usize{ 0, 1, population };
const Phase = enum { issue, edit_policy, revoke };
const Measure = struct {
    rows: usize = 0,
    bytes: usize = 0,
    times: r.Samples = .{},
};

fn Work(comptime engine: Engine) type {
    return struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        db: *engine.Type(),
        owner: loam.core.ObjectId = undefined,
        store: loam.core.Store,
        capabilities: access.storage.Capabilities = undefined,
        parent_use: *access.storage.Use = undefined,
        parent_resource: core.ResourceId = undefined,
        parent_grant: core.GrantId = undefined,

        reads: usize = 0,
        writes: usize = 0,
        measuring: ?*Measure = null,
        pub const load = @import("executor.zig").load;

        pub fn finish(self: *@This(), ticket: loam.core.Ticket) !void {
            const batch = try self.store.beginWrite(ticket);
            const start = if (self.measuring != null) r.now(self.io) else 0;
            const outcome = self.db.commit(batch);
            if (self.measuring) |m| {
                m.times.add(r.elapsed(self.io, start));
                m.rows += batch.changes.len;
                for (batch.changes) |change| if (change.staged) |row| {
                    m.bytes += row.bytes.len;
                };
            }
            try @import("executor.zig").complete(self, ticket, outcome);
        }

        fn check(self: *@This(), id: core.GrantId, target: core.ResourceId, key: core.Policy.Key) !void {
            var view: access.storage.Read = undefined;
            try view.init(self.allocator, &self.store, self.owner, managed.record_capacity, null);
            defer view.deinit() catch unreachable;
            for (0..128) |_| {
                try setup.pump(self, &view);
                var grants = try view.grantView();
                var resources = try view.resourceView();
                grants.require(&resources, &view.header.policy, id, target, .{ .permissions = &.{key} }) catch |err| {
                    if (err == error.RecordUnloaded) continue;
                    return err;
                };
                return;
            }
            return error.NoProgress;
        }

        fn measure(self: *@This(), m: *Measure, command: core.GrantPlan.Command) !core.GrantId {
            self.measuring = m;
            defer self.measuring = null;
            return setup.issue(self, command);
        }

        fn round(self: *@This(), children: usize, results: *std.EnumArray(Phase, Measure)) !void {
            const policy = try core.Policy.init(.{ .id = @fromBackingInt(1), .permissions = &.{ read, edit } });
            try self.store.begin();
            self.owner = try access.storage.stage.createOwner(&self.store, @fromBackingInt(1), policy, .{ .max_grant_children = population });
            try self.finish(try self.store.prepare());
            const target = try setup.resource(self, null);
            const terms: core.Terms = .{ .scope = .{ .object = target }, .policy = try policy.value(&.{ read, edit }, &.{}) };
            const root: core.GrantPlan.Command = .{ .issue_root = .{ .ceiling = terms, .configured = terms, .delegation_depth = 1 } };
            const parent = try self.measure(results.getPtr(.issue), root);
            const other = try setup.issue(self, root);
            var last = parent;
            for (0..population) |i| {
                const child = try setup.issue(self, .{ .derive = .{ .parent = if (i < children) parent else other, .request = .{ .ceiling = terms, .configured = terms } } });
                if (i < children) last = child;
            }
            try self.check(last, target, edit);
            _ = try self.measure(results.getPtr(.edit_policy), .{ .set_policy = .{ .grant = parent, .terms = .{ .scope = terms.scope, .policy = try policy.value(&.{read}, &.{}) } } });
            try self.check(last, target, read);
            if (self.check(last, target, edit)) return error.EditIgnored else |err| if (err != error.Denied) return err;
            _ = try self.measure(results.getPtr(.revoke), .{ .revoke = parent });
            if (self.check(last, target, read)) return error.RevocationIgnored else |err| if (err != error.Revoked) return err;
            try self.check(other, target, edit);
            self.parent_grant = other;
            self.parent_resource = target;
        }

        fn receivers(self: *@This(), report: *std.ArrayList(u8), rounds: usize) !void {
            self.capabilities = try .init(self.allocator, &self.store, .{});
            defer self.capabilities.deinit() catch unreachable;
            const lease = try self.load(try setup.useDescriptor(self, &self.capabilities, self.parent_grant, .rooted));
            self.parent_use = self.capabilities.restoreUse(lease) catch |err| {
                try self.store.release(lease);
                return err;
            };
            try self.store.release(lease);
            defer self.parent_use.release();

            const capacity = access.records.ObservationIndexRecord.capacity;
            var ids: [capacity]loam.core.ObjectId = undefined;
            var cursors: [capacity]access.storage.Observation.Cursor = undefined;
            var registered: usize = 0;
            for ([_]usize{ 1, capacity }) |n| {
                while (registered < n) : (registered += 1) {
                    const id = try observers.register(self, @splat(@intCast(registered + 1)));
                    ids[registered] = id;
                    cursors[registered] = (try observers.poll(self, id, null)).cursor;
                }
                var times: r.Samples = .{};
                const writes = self.writes;
                for (0..rounds) |i| try observers.fanout(self, self.io, ids[0..n], cursors[0..n], i % 2 == 0, .all, &times);
                if (self.writes - writes != rounds) return error.ObservationReadWrite;
                const t = times.summarize();
                try r.emit(self.allocator, report, "receivers engine={s} count={d} rounds={d} poll_all_p50_ns={d} poll_all_p95_ns={d}\n", .{ @tagName(engine), n, rounds, t.p50_ns, t.p95_ns });
            }
            for (ids) |id| try observers.cancel(self, id);
        }
    };
}

fn sample(comptime engine: Engine, init: std.process.Init, report: *std.ArrayList(u8), observer_rounds: usize, children: usize, results: *std.EnumArray(Phase, Measure)) !void {
    const path = try init.gpa.printSentinel("zig-out/loam-grants-{d}", .{r.now(init.io)}, 0);
    defer init.gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(init.io, path, .default_dir);
    defer cwd.deleteTree(init.io, path) catch unreachable;
    var db = try engine.Type().open(path, .{ .opening = .{ .id = @fromBackingInt(76), .mode = .create } });
    defer db.close() catch unreachable;
    var work: Work(engine) = .{
        .allocator = init.gpa,
        .io = init.io,
        .db = &db,
        .store = try loam.core.Store.init(init.gpa, db.metadata, &access.records.profile.schemas, limits),
    };
    defer work.store.deinit() catch unreachable;
    try work.round(children, results);
    if (observer_rounds != 0) try work.receivers(report, observer_rounds);
}

pub fn run(init: std.process.Init, report: *std.ArrayList(u8), smoke: bool, engines: []const Engine) !void {
    const count: usize = if (smoke) 1 else 32;
    const rounds: usize = if (smoke) 2 else count;
    for (engines) |engine| {
        var results: [splits.len]std.EnumArray(Phase, Measure) = @splat(.initFill(.{}));
        for (0..count) |i| {
            for (0..splits.len) |j| {
                const index = (i + j) % splits.len;
                switch (engine) {
                    inline else => |known| try sample(known, init, report, if (i == 0 and index == 0) rounds else 0, splits[index], &results[index]),
                }
            }
        }
        for (splits, &results) |children, *result| {
            for (std.enums.values(Phase)) |phase| {
                const m = result.getPtr(phase);
                if (m.times.count != count or m.rows != results[0].getPtr(phase).rows) return error.GrantWriteCost;
                const t = m.times.summarize();
                try r.emit(init.gpa, report, "grant engine={s} children={d} phase={s} samples={d} rows_total={d} staged_bytes_total={d} commit_p50_ns={d} commit_p95_ns={d}\n", .{
                    @tagName(engine), children, @tagName(phase), count, m.rows, m.bytes, t.p50_ns, t.p95_ns,
                });
            }
        }
    }
}
