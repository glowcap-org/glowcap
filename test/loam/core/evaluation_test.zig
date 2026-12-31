//! Suspended reads and emitted writes share one transaction. Each read yields
//! once. Backend borrows are overwritten at the next KV call. These probes
//! cover name indexing, shared strong targets and collection queue accounting.
const std = @import("std");
const core = @import("glowcap").loam.core;
const f = @import("fixture.zig");
const gpa = std.testing.allocator;
const schemas = [_]core.Schema{
    .{ .id = 7, .version = 1, .max_payload = 256, .max_edges = 8 },
    .{ .id = 8, .version = 1, .max_payload = 256, .max_edges = 8, .name_offset = 0 },
};

const Kv = struct {
    const Row = struct { key: []u8, value: []u8 };
    rows: std.ArrayList(Row) = .empty,
    pending: ?usize = null,
    key: [35]u8 = undefined,
    borrowed: [1024]u8 = undefined,
    writes: usize = 0,
    reads: usize = 0,
    removals: usize = 0,
    refuse_after: ?usize = null,

    fn deinit(self: *Kv) void {
        for (self.rows.items) |row| {
            gpa.free(row.key);
            gpa.free(row.value);
        }
        self.rows.deinit(gpa);
    }
    pub fn get(self: *Kv, key: []const u8) !?[]const u8 {
        @memset(&self.borrowed, 0xa5);
        if (self.pending) |length| {
            try std.testing.expectEqualSlices(u8, self.key[0..length], key);
            self.pending = null;
            self.reads += 1;
            for (self.rows.items) |row| if (std.mem.eql(u8, row.key, key)) {
                @memcpy(self.borrowed[0..row.value.len], row.value);
                return self.borrowed[0..row.value.len];
            };
            return null;
        }
        @memcpy(self.key[0..key.len], key);
        self.pending = key.len;
        return error.RecordUnloaded;
    }
    pub fn put(self: *Kv, key: []const u8, bytes: []const u8) !void {
        if (self.refuse_after == self.writes) return error.RecordUnloaded;
        const value = try gpa.dupe(u8, bytes);
        errdefer gpa.free(value);
        for (self.rows.items) |*row| if (std.mem.eql(u8, row.key, key)) {
            gpa.free(row.value);
            row.value = value;
            self.writes += 1;
            @memset(&self.borrowed, 0xa5);
            return;
        };
        const owned_key = try gpa.dupe(u8, key);
        errdefer gpa.free(owned_key);
        try self.rows.append(gpa, .{ .key = owned_key, .value = value });
        self.writes += 1;
        @memset(&self.borrowed, 0xa5);
    }
    pub fn remove(self: *Kv, key: []const u8) !void {
        if (self.refuse_after == self.writes) return error.RecordUnloaded;
        for (self.rows.items, 0..) |row, i| if (std.mem.eql(u8, row.key, key)) {
            gpa.free(row.key);
            gpa.free(row.value);
            _ = self.rows.swapRemove(i);
            self.removals += 1;
            self.writes += 1;
            @memset(&self.borrowed, 0xa5);
            return;
        };
        return error.UnexpectedRemoval;
    }
    pub fn next(_: *Kv, _: []const u8, _: ?[]const u8) !?core.CollectionRow {
        return error.UnsupportedCollection;
    }
};

fn object(sequence: u64) core.ObjectId {
    return .{ .store = f.id, .incarnation = 1, .sequence = sequence };
}
fn batch(changes: []const core.Mutation) core.Batch {
    const ticket: core.Ticket = .{ .store = f.id, .incarnation = 1, .revision = 5, .sequence = 1 };
    return .{ .ticket = ticket, .changes = changes, .limits = f.limits.records, .schemas = &schemas };
}
fn staged(bytes: []u8) !core.Staged {
    return .decode(bytes, f.limits.records, &schemas);
}
fn advance(cursor: *core.Batch.Evaluation, kv: *Kv) !core.Metadata {
    for (0..128) |_| {
        return cursor.advance(kv) catch |err| {
            if (err == error.RecordUnloaded) continue;
            return err;
        };
    }
    return error.EvaluationDidNotFinish;
}

test "loam batch bounds staged edges before using fixed commit scratch" {
    const Limits = @import("glowcap").loam.records.Limits;
    const cap = Limits.max_edges_bound;
    const schema = [_]core.Schema{.{ .id = 7, .version = 1, .max_payload = 0, .max_edges = cap + 1 }};
    const limits: Limits = .{ .max_edges = cap + 1, .max_record_bytes = 128 * 1024 };
    const edges: [cap + 1]core.Edge = @splat(.{ .target = object(2), .strength = .weak });
    for ([_]usize{ cap, cap + 1 }) |count| {
        var kv: Kv = .{};
        defer kv.deinit();
        const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5 };
        try kv.put("m", &old.encode());
        kv.writes = 0;
        const row: core.Record = .{ .id = object(1), .revision = 6, .schema = 7, .payload = "", .edges = edges[0..count] };
        const bytes = try row.encodeAlloc(gpa, limits, &schema);
        defer gpa.free(bytes);
        const change: core.Mutation = .{ .id = row.id, .expected = null, .staged = try core.Staged.decode(bytes, limits, &schema) };
        var submitted = batch(&.{change});
        submitted.schemas = &schema;
        submitted.limits = limits;
        var invalid = core.Batch.Evaluation.init(&submitted);
        try std.testing.expectError(error.InvalidLimits, advance(&invalid, &kv));
        try std.testing.expectEqual(0, kv.reads);
        submitted.limits.max_edges = cap;
        submitted.limits.max_record_bytes = bytes.len - 1;
        var oversized = core.Batch.Evaluation.init(&submitted);
        try std.testing.expectError(error.RecordTooLarge, advance(&oversized, &kv));
        try std.testing.expectEqual(0, kv.writes);
        submitted.limits.max_record_bytes = bytes.len;
        var cursor = core.Batch.Evaluation.init(&submitted);
        if (count == cap) {
            _ = try advance(&cursor, &kv);
        } else {
            try std.testing.expectError(error.RecordTooLarge, advance(&cursor, &kv));
            try std.testing.expectEqual(0, kv.writes);
        }
    }
}

test "loam batch resumes every read without repeating writes or queue accounting" {
    try trace(null);
}

test "loam batch refuses suspension at every write including name and barrier helpers" {
    for (0..10) |after| try trace(after);
}

fn trace(refuse_after: ?usize) !void {
    var kv: Kv = .{};
    defer kv.deinit();
    const external: core.Record = .{ .id = object(200), .revision = 5, .schema = 7, .payload = "external", .rooted = true };
    const old_bytes = try external.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(old_bytes);
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5, .objects = 1, .roots = 1, .record_bytes = old_bytes.len, .collection = .{ .phase = .trace } };
    try kv.put("m", &old.encode());
    try kv.put(&external.id.key(), old_bytes);
    kv.writes = 0;
    kv.refuse_after = refuse_after;
    const root: core.Record = .{ .id = object(1), .revision = 6, .schema = 7, .payload = "root", .rooted = true, .edges = &.{ .{ .target = object(2) }, .{ .target = external.id } } };
    const child: core.Record = .{ .id = object(2), .revision = 6, .schema = 8, .payload = &@as([16]u8, @splat(0x42)), .edges = &.{.{ .target = external.id }} };
    const root_bytes = try root.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(root_bytes);
    const child_bytes = try child.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(child_bytes);
    const changes = [_]core.Mutation{
        .{ .id = root.id, .expected = null, .staged = try staged(root_bytes) },
        .{ .id = child.id, .expected = null, .staged = try staged(child_bytes) },
    };
    const submitted = batch(&changes);
    var cursor = core.Batch.Evaluation.init(&submitted);
    if (refuse_after) |after| {
        try std.testing.expectError(error.WriteWouldBlock, advance(&cursor, &kv));
        try std.testing.expectEqual(after, kv.writes);
        kv.refuse_after = null;
        try std.testing.expectError(error.InvalidBatch, cursor.advance(&kv));
        try std.testing.expectEqual(after, kv.writes);
        return;
    }
    const installed = try advance(&cursor, &kv);
    try std.testing.expectEqual(@as(u64, 6), installed.revision);
    try std.testing.expectEqual(@as(u64, 3), installed.objects);
    try std.testing.expectEqual(@as(u64, 2), installed.roots);
    try std.testing.expectEqual(old_bytes.len + root_bytes.len + child_bytes.len, installed.record_bytes);
    try std.testing.expectEqual(@as(u64, 3), installed.collection.tail);
    try std.testing.expectEqual(@as(usize, 10), kv.writes);
    try std.testing.expectError(error.StaleCompletion, cursor.advance(&kv));
    try std.testing.expectEqual(@as(usize, 10), kv.writes);
}

test "loam batch refuses a repeated or unordered record before any write" {
    var kv: Kv = .{};
    defer kv.deinit();
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5 };
    try kv.put("m", &old.encode());
    kv.writes = 0;
    var bytes: [2][]u8 = undefined;
    for (&bytes, 1..) |*out, sequence| {
        const record: core.Record = .{ .id = object(sequence), .revision = 6, .schema = 7, .payload = "row" };
        out.* = try record.encodeAlloc(gpa, f.limits.records, &schemas);
    }
    defer for (bytes) |row| gpa.free(row);
    const cases = [_]struct { changes: [2]core.Mutation, refusal: anyerror }{
        .{ .changes = .{ .{ .id = object(1), .expected = null, .staged = try staged(bytes[0]) }, .{ .id = object(1), .expected = null, .staged = try staged(bytes[0]) } }, .refusal = error.DuplicateMutation },
        .{ .changes = .{ .{ .id = object(2), .expected = null, .staged = try staged(bytes[1]) }, .{ .id = object(1), .expected = null, .staged = try staged(bytes[0]) } }, .refusal = error.InvalidBatch },
    };
    for (&cases) |*case| {
        const submitted = batch(&case.changes);
        var cursor = core.Batch.Evaluation.init(&submitted);
        try std.testing.expectError(case.refusal, advance(&cursor, &kv));
        try std.testing.expectEqual(@as(usize, 0), kv.writes);
    }
}

test "loam batch write suspension is terminal after successful validation" {
    var kv: Kv = .{};
    defer kv.deinit();
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5 };
    try kv.put("m", &old.encode());
    const record: core.Record = .{ .id = object(1), .revision = 6, .schema = 7, .payload = "write" };
    const bytes = try record.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(bytes);
    const changes = [_]core.Mutation{.{ .id = record.id, .expected = null, .staged = try staged(bytes) }};
    const submitted = batch(&changes);
    var cursor = core.Batch.Evaluation.init(&submitted);
    kv.refuse_after = kv.writes;
    try std.testing.expectError(error.WriteWouldBlock, advance(&cursor, &kv));
    kv.refuse_after = null;
    try std.testing.expectError(error.InvalidBatch, cursor.advance(&kv));
    try std.testing.expectEqual(@as(usize, 1), kv.writes);
}

test "loam batch fetches only the strong targets a rewrite introduces" {
    // An ordered edit drops 2, keeps 3 and adds 4. A reorder with
    // repeated targets forces the index and promotes 4 from weak to strong.
    try checkRewrite(&.{ .{ .target = object(2) }, .{ .target = object(3) } }, &.{ .{ .target = object(3) }, .{ .target = object(4) } });
    try checkRewrite(&.{
        .{ .target = object(3) }, .{ .target = object(2) }, .{ .target = object(4), .strength = .weak },
    }, &.{
        .{ .target = object(2) }, .{ .target = object(3) }, .{ .target = object(2) },
        .{ .target = object(3) }, .{ .target = object(4) }, .{ .target = object(5), .strength = .weak },
    });
}

test "loam batch that takes a new name adds to the store however small its records" {
    try std.testing.expectEqual(core.size.Kind.shrinks, try kindOfReplacing(7, .none, 1, false));
    try std.testing.expectEqual(core.size.Kind.adds, try kindOfReplacing(8, .none, 1, false));
    try std.testing.expectEqual(core.size.Kind.removes, try kindOfReplacing(8, .declared, 1, false));
    // A named batch is no net removal, and one with more records and fewer
    // bytes is.
    try std.testing.expectEqual(core.size.Kind.adds, try kindOfReplacing(8, .net, 1, false));
    try std.testing.expectEqual(core.size.Kind.removes, try kindOfReplacing(7, .net, 2, false));
    // More record bytes are an add unless the writer declared the removal.
    try std.testing.expectEqual(core.size.Kind.adds, try kindOfReplacing(7, .net, 2, true));
    try std.testing.expectEqual(core.size.Kind.removes, try kindOfReplacing(7, .declared, 2, true));
}

test "loam batch that leaves more records adds to the store however small they are" {
    try std.testing.expectEqual(core.size.Kind.adds, try kindOfReplacing(7, .none, 2, false));
}

test "loam batch that writes a record again shrinks, though its revision is longer" {
    try std.testing.expectEqual(core.size.Kind.shrinks, try kindOfRewriting("the same payload", 9, 10));
    try std.testing.expectEqual(core.size.Kind.adds, try kindOfRewriting("the same payload!", 9, 10));
    // A staged revision shorter than the stored one is refused.
    try std.testing.expectError(error.Corrupt, kindOfRewriting("the same payload", 10, 9));
}

test "loam batch counts no bytes of a tracking record" {
    try std.testing.expectEqual(core.size.Kind.adds, try kindOfRewritingAs(7, "a longer payload than it was", 9, 10));
    try std.testing.expectEqual(core.size.Kind.shrinks, try kindOfRewritingAs(9, "a longer payload than it was", 9, 10));
}

test "loam batch deletes a record its writer owns at any revision, and refuses one that is gone" {
    var kv: Kv = .{};
    defer kv.deinit();
    const owned: core.Record = .{ .id = object(1), .revision = 3, .schema = 7, .payload = "written once" };
    const bytes = try owned.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(bytes);
    try kv.put(&owned.id.key(), bytes);
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5, .objects = 1, .roots = 0, .record_bytes = bytes.len };
    try kv.put("m", &old.encode());
    const changes = [_]core.Mutation{.{ .id = object(1), .expected = null, .staged = null, .any_revision = true }};
    var submitted = batch(&changes);
    var cursor = core.Batch.Evaluation.init(&submitted);
    const next = try advance(&cursor, &kv);
    try std.testing.expectEqual(@as(u64, 0), next.objects);
    try std.testing.expectEqual(@as(u64, 0), next.record_bytes);
    try std.testing.expectEqual(core.size.Kind.shrinks, cursor.kind());
    const absent = [_]core.Mutation{.{ .id = object(2), .expected = null, .staged = null, .any_revision = true }};
    var empty: Kv = .{};
    defer empty.deinit();
    const none: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5, .objects = 0, .roots = 0, .record_bytes = 0 };
    try empty.put("m", &none.encode());
    submitted = batch(&absent);
    var gone = core.Batch.Evaluation.init(&submitted);
    try std.testing.expectError(error.Gone, advance(&gone, &empty));
}

fn kindOfRewriting(payload: []const u8, from: u64, to: u64) !core.size.Kind {
    return kindOfRewritingAs(7, payload, from, to);
}

/// The kind of a batch that replaces a record of `schema` written at
/// revision `from` with `payload` at revision `to`. Schema 9 is a tracking
/// schema.
fn kindOfRewritingAs(schema: u64, payload: []const u8, from: u64, to: u64) !core.size.Kind {
    const tracked = [_]core.Schema{
        .{ .id = 7, .version = 1, .max_payload = 256, .max_edges = 8 },
        .{ .id = 9, .version = 1, .max_payload = 256, .max_edges = 8, .tracking = true },
    };
    var kv: Kv = .{};
    defer kv.deinit();
    const previous: core.Record = .{ .id = object(1), .revision = from, .schema = schema, .payload = "the same payload" };
    const old_bytes = try previous.encodeAlloc(gpa, f.limits.records, &tracked);
    defer gpa.free(old_bytes);
    try kv.put(&previous.id.key(), old_bytes);
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = from, .objects = 1, .roots = 0, .record_bytes = old_bytes.len };
    try kv.put("m", &old.encode());
    const record: core.Record = .{ .id = object(1), .revision = to, .schema = schema, .payload = payload };
    const bytes = try record.encodeAlloc(gpa, f.limits.records, &tracked);
    defer gpa.free(bytes);
    const changes = [_]core.Mutation{.{ .id = object(1), .expected = from, .staged = try .decode(bytes, f.limits.records, &tracked) }};
    var submitted = batch(&changes);
    submitted.schemas = &tracked;
    submitted.ticket.revision = from;
    var cursor = core.Batch.Evaluation.init(&submitted);
    _ = try advance(&cursor, &kv);
    return cursor.kind();
}

const grown_payload = @as([256]u8, @splat('x'));

/// The kind of a batch that deletes one record and creates `count` smaller
/// ones of `schema`, whose records are named when it is 8. Together they
/// hold fewer record bytes than the one deleted, or more when `grown`.
fn kindOfReplacing(schema: u64, removal: core.Batch.Removal, count: usize, grown: bool) !core.size.Kind {
    var kv: Kv = .{};
    defer kv.deinit();
    const previous: core.Record = .{ .id = object(1), .revision = 5, .schema = 7, .payload = "a payload longer than both of the records that replace it, with their headers and all that they carry besides" };
    const old_bytes = try previous.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(old_bytes);
    try kv.put(&previous.id.key(), old_bytes);
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5, .objects = 1, .roots = 0, .record_bytes = old_bytes.len };
    try kv.put("m", &old.encode());
    const record: core.Record = .{ .id = object(2), .revision = 6, .schema = schema, .payload = if (grown) &grown_payload else "sixteen byte name"[0..16] };
    const bytes = try record.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(bytes);
    const second: core.Record = .{ .id = object(3), .revision = 6, .schema = schema, .payload = "" };
    const second_bytes = try second.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(second_bytes);
    try std.testing.expectEqual(!grown, bytes.len + second_bytes.len < old_bytes.len);
    const changes = [_]core.Mutation{ .{ .id = object(1), .expected = 5, .staged = null }, .{ .id = object(2), .expected = null, .staged = try staged(bytes) }, .{ .id = object(3), .expected = null, .staged = try staged(second_bytes) } };
    var submitted = batch(changes[0 .. 1 + count]);
    submitted.removal = removal;
    var cursor = core.Batch.Evaluation.init(&submitted);
    _ = try advance(&cursor, &kv);
    return cursor.kind();
}

fn checkRewrite(before: []const core.Edge, after: []const core.Edge) !void {
    var kv: Kv = .{};
    defer kv.deinit();
    var record_bytes: usize = 0;
    for (2..5) |sequence| {
        const target: core.Record = .{ .id = object(sequence), .revision = 5, .schema = 7, .payload = "target", .rooted = true };
        const bytes = try target.encodeAlloc(gpa, f.limits.records, &schemas);
        defer gpa.free(bytes);
        record_bytes += bytes.len;
        try kv.put(&target.id.key(), bytes);
    }
    const previous: core.Record = .{ .id = object(1), .revision = 5, .schema = 7, .payload = "old", .rooted = true, .edges = before };
    const old_bytes = try previous.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(old_bytes);
    record_bytes += old_bytes.len;
    try kv.put(&previous.id.key(), old_bytes);
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5, .objects = 4, .roots = 4, .record_bytes = record_bytes };
    try kv.put("m", &old.encode());
    // Only target 4 is fetched, in addition to metadata and the previous row.
    const record: core.Record = .{ .id = object(1), .revision = 6, .schema = 7, .payload = "rewritten", .rooted = true, .edges = after };
    const bytes = try record.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(bytes);
    const changes = [_]core.Mutation{.{ .id = object(1), .expected = 5, .staged = try staged(bytes) }};
    const submitted = batch(&changes);
    var cursor = core.Batch.Evaluation.init(&submitted);
    kv.reads = 0;
    const installed = try advance(&cursor, &kv);
    try std.testing.expectEqual(@as(u64, 6), installed.revision);
    try std.testing.expectEqual(@as(u64, 4), installed.objects);
    try std.testing.expectEqual(@as(usize, 3), kv.reads);
    const target_key = object(4).key();
    try std.testing.expectEqualSlices(u8, &target_key, kv.key[0..target_key.len]);
}

test "loam batch retains replacement and deletion accounting across suspended edge reads" {
    for ([_]bool{ false, true }) |refuse_remove| try replacement(refuse_remove);
}

fn replacement(refuse_remove: bool) !void {
    var kv: Kv = .{};
    defer kv.deinit();
    var old_bytes: usize = 0;
    for (1..4) |sequence| {
        const previous: core.Record = .{ .id = object(sequence), .revision = 5, .schema = 7, .payload = "old", .rooted = sequence != 2 };
        const bytes = try previous.encodeAlloc(gpa, f.limits.records, &schemas);
        defer gpa.free(bytes);
        old_bytes += bytes.len;
        try kv.put(&previous.id.key(), bytes);
    }
    const old: core.Metadata = .{ .store = f.id, .incarnation = 1, .revision = 5, .objects = 3, .roots = 2, .record_bytes = old_bytes };
    try kv.put("m", &old.encode());
    const record: core.Record = .{ .id = object(1), .revision = 6, .schema = 7, .payload = "replacement", .edges = &.{ .{ .target = object(3) }, .{ .target = object(3) } } };
    const bytes = try record.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(bytes);
    const changes = [_]core.Mutation{
        .{ .id = object(1), .expected = 5, .staged = try staged(bytes) },
        .{ .id = object(2), .expected = 5, .staged = null },
    };
    const submitted = batch(&changes);
    var cursor = core.Batch.Evaluation.init(&submitted);
    kv.writes = 0;
    if (refuse_remove) {
        kv.refuse_after = 1;
        try std.testing.expectError(error.WriteWouldBlock, advance(&cursor, &kv));
        try std.testing.expectEqual(@as(usize, 0), kv.removals);
        try std.testing.expectEqual(@as(usize, 1), kv.writes);
        kv.refuse_after = null;
        try std.testing.expectError(error.InvalidBatch, cursor.advance(&kv));
        return;
    }
    const installed = try advance(&cursor, &kv);
    try std.testing.expectEqual(@as(u64, 6), installed.revision);
    try std.testing.expectEqual(@as(u64, 2), installed.objects);
    try std.testing.expectEqual(@as(u64, 1), installed.roots);
    const surviving: core.Record = .{ .id = object(3), .revision = 5, .schema = 7, .payload = "old", .rooted = true };
    const survivor = try surviving.encodeAlloc(gpa, f.limits.records, &schemas);
    defer gpa.free(survivor);
    try std.testing.expectEqual(bytes.len + survivor.len, installed.record_bytes);
    try std.testing.expectEqual(@as(usize, 1), kv.removals);
    try std.testing.expectEqual(@as(usize, 3), kv.writes);
}
