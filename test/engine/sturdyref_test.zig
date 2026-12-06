const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const engine = glowcap.ocapn.engine;
const session = glowcap.ocapn.session;

const sturdyref = engine.sturdyref;
const fetch = engine.fetch;

test "sturdyref cache stores, reconstructs, and overwrites by swissnum" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    try s.registerImport(.from(7));
    try s.registerImport(.from(9));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(7), .kind = .promise });
    const first = s.sturdyrefCacheLookup("alpha") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 7), first.far.import_position.int());
    try std.testing.expectEqual(model.RefKind.promise, first.far.kind);
    try std.testing.expect(s.sturdyrefCacheLookup("beta") == null);

    // Idempotent on swissnum: last-wins overwrite, no new row.
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(9), .kind = .object });
    const overwritten = s.sturdyrefCacheLookup("alpha") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 9), overwritten.far.import_position.int());
    try std.testing.expectEqual(model.RefKind.object, overwritten.far.kind);
    try std.testing.expectEqual(@as(usize, 1), s.sturdyref_cache.items.len);
}

test "sturdyref cache evicts the oldest entry past the cap" {
    const allocator = std.testing.allocator;
    var s = session.Session.initWith(allocator, .{
        .limits = .{ .max_sturdyref_cache_entries = 2 },
    });
    defer s.deinit();

    for ([_]u64{ 1, 2, 3 }) |position| try s.registerImport(.from(position));
    try s.cacheSturdyrefEnlivenment("a", .{ .import_position = .from(1), .kind = .object });
    try s.cacheSturdyrefEnlivenment("b", .{ .import_position = .from(2), .kind = .object });
    try s.cacheSturdyrefEnlivenment("c", .{ .import_position = .from(3), .kind = .object });

    try std.testing.expect(s.sturdyrefCacheLookup("a") == null);
    try std.testing.expectEqual(@as(u64, 2), s.sturdyrefCacheLookup("b").?.far.import_position.int());
    try std.testing.expectEqual(@as(u64, 3), s.sturdyrefCacheLookup("c").?.far.import_position.int());
}

test "sturdyref cache cap of zero disables caching" {
    const allocator = std.testing.allocator;
    var s = session.Session.initWith(allocator, .{
        .limits = .{ .max_sturdyref_cache_entries = 0 },
    });
    defer s.deinit();

    try s.cacheSturdyrefEnlivenment("a", .{ .import_position = .from(1), .kind = .object });
    try std.testing.expect(s.sturdyrefCacheLookup("a") == null);
    try std.testing.expectEqual(@as(usize, 0), s.sturdyref_cache.items.len);
}

const ReleasePath = enum { caller_gc_export, session_gc_export, session_retain };

/// Take the import at `position` as `path`'s holder would.
fn holdImport(s: *session.Session, path: ReleasePath, position: u64) !void {
    switch (path) {
        .caller_gc_export => try s.registerImport(.from(position)),
        .session_gc_export, .session_retain => try s.retainImportForSession(.from(position)),
    }
}

/// Release the one retain `holdImport` took, retiring the row.
fn releaseImport(s: *session.Session, path: ReleasePath, position: u64) !void {
    switch (path) {
        .caller_gc_export => try s.recordSend(.{ .gc_export = .{ .positions = &.{position}, .deltas = &.{1} } }),
        .session_gc_export => s.recordSessionImportRelease(.{ .positions = &.{position}, .deltas = &.{1} }),
        .session_retain => s.releaseSessionImportRetain(.from(position)),
    }
}

test "a cached swissnum misses as soon as its import retires, on every release path" {
    for (std.enums.values(ReleasePath)) |path| {
        var s = session.Session.init(std.testing.allocator);
        defer s.deinit();

        try holdImport(&s, path, 9);
        try s.cacheSturdyrefEnlivenment("swiss", .{ .import_position = .from(9), .kind = .object });
        try std.testing.expect(s.sturdyrefCacheLookup("swiss") != null);
        try releaseImport(&s, path, 9);
        try std.testing.expect(!s.holdsImport(.from(9)));
        try std.testing.expect(s.sturdyrefCacheLookup("swiss") == null);
    }
}

test "a reused import position answers only the swissnum cached under it" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.registerImport(.from(7));
    try s.cacheSturdyrefEnlivenment("first", .{ .import_position = .from(7), .kind = .object });
    try s.recordSend(.{ .gc_export = .{ .positions = &.{7}, .deltas = &.{1} } });
    // The partner reuses 7 for another object, and a second swissnum names it.
    try s.registerImport(.from(7));
    try s.cacheSturdyrefEnlivenment("second", .{ .import_position = .from(7), .kind = .object });
    try std.testing.expect(s.sturdyrefCacheLookup("first") == null);
    try std.testing.expectEqual(@as(u64, 7), s.sturdyrefCacheLookup("second").?.far.import_position.int());
}

test "two swissnums naming one import hit together and miss together" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    // Two wire retains keep position 7 alive across the first release.
    try s.registerImport(.from(7));
    try s.registerImport(.from(7));
    try s.registerImport(.from(8));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(7), .kind = .object });
    try s.cacheSturdyrefEnlivenment("alias", .{ .import_position = .from(7), .kind = .object });
    try s.cacheSturdyrefEnlivenment("other", .{ .import_position = .from(8), .kind = .object });

    try s.recordSend(.{ .gc_export = .{ .positions = &.{7}, .deltas = &.{1} } });
    try std.testing.expect(s.sturdyrefCacheLookup("alpha") != null);
    try std.testing.expect(s.sturdyrefCacheLookup("alias") != null);

    try s.recordSend(.{ .gc_export = .{ .positions = &.{7}, .deltas = &.{1} } });
    try std.testing.expect(s.sturdyrefCacheLookup("alpha") == null);
    try std.testing.expect(s.sturdyrefCacheLookup("alias") == null);
    try std.testing.expectEqual(@as(u64, 8), s.sturdyrefCacheLookup("other").?.far.import_position.int());
}

test "enlivening a stale swissnum again overwrites its row in place" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.registerImport(.from(7));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(7), .kind = .object });
    try s.recordSend(.{ .gc_export = .{ .positions = &.{7}, .deltas = &.{1} } });
    try std.testing.expectEqual(@as(usize, 1), s.sturdyref_cache.items.len);

    try s.registerImport(.from(9));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(9), .kind = .object });
    try std.testing.expectEqual(@as(usize, 1), s.sturdyref_cache.items.len);
    try std.testing.expectEqual(@as(u64, 9), s.sturdyrefCacheLookup("alpha").?.far.import_position.int());
}

test "the generation count restarts with an empty cache when it runs out" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    for (1..5) |position| try s.registerImport(.from(position));
    try s.cacheSturdyrefEnlivenment("one", .{ .import_position = .from(1), .kind = .object });
    try s.cacheSturdyrefEnlivenment("two", .{ .import_position = .from(2), .kind = .object });
    s.sturdyref_generation = std.math.maxInt(u24) - 1;

    // The last generation is issued, then the next naming restarts the count.
    try s.cacheSturdyrefEnlivenment("three", .{ .import_position = .from(3), .kind = .object });
    try std.testing.expectEqual(@as(u24, std.math.maxInt(u24)), s.sturdyref_generation);
    try std.testing.expectEqual(@as(usize, 3), s.sturdyref_cache.items.len);
    try s.cacheSturdyrefEnlivenment("four", .{ .import_position = .from(4), .kind = .object });
    try std.testing.expectEqual(@as(u24, 1), s.sturdyref_generation);
    try std.testing.expectEqual(@as(usize, 1), s.sturdyref_cache.items.len);
    try std.testing.expectEqual(@as(usize, 1), s.sturdyref_cache_index.count());

    for ([_][]const u8{ "one", "two", "three" }) |name| try std.testing.expect(s.sturdyrefCacheLookup(name) == null);
    try std.testing.expectEqual(@as(u64, 4), s.sturdyrefCacheLookup("four").?.far.import_position.int());
    // A row named before the restart takes a fresh generation when named again.
    try s.cacheSturdyrefEnlivenment("one", .{ .import_position = .from(1), .kind = .object });
    try std.testing.expectEqual(@as(u24, 2), s.imports.sturdyrefGeneration(.from(1)));
    try std.testing.expectEqual(@as(u64, 1), s.sturdyrefCacheLookup("one").?.far.import_position.int());
    try session.audit.check(&s);
}

test "retiring an import the cache does not name leaves a full cache whole" {
    var s = session.Session.initWith(std.testing.allocator, .{
        .limits = .{ .max_sturdyref_cache_entries = 4 },
    });
    defer s.deinit();

    const names = [_][]const u8{ "a", "b", "c", "d" };
    for (names, 1..) |name, position| {
        try s.registerImport(.from(position));
        try s.cacheSturdyrefEnlivenment(name, .{ .import_position = .from(position), .kind = .object });
    }
    try s.registerImport(.from(50));
    try s.recordSend(.{ .gc_export = .{ .positions = &.{50}, .deltas = &.{1} } });
    try std.testing.expect(!s.holdsImport(.from(50)));
    for (names, 1..) |name, position| {
        try std.testing.expectEqual(@as(u64, position), s.sturdyrefCacheLookup(name).?.far.import_position.int());
    }
}

test "sturdyref cache keeps an enlivenment of the partner's bootstrap object" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    // The bootstrap import is held for the whole session and has no row to mark.
    const root: model.FarRef = .{ .import_position = .from(session.bootstrap_position), .kind = .object };
    try s.cacheSturdyrefEnlivenment("root", root);
    try std.testing.expectEqual(session.bootstrap_position, s.sturdyrefCacheLookup("root").?.far.import_position.int());
}

test "the audit refuses a sturdyref cache entry with a generation not yet issued" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.registerImport(.from(7));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(7), .kind = .object });
    try session.audit.check(&s);

    const entry = &s.sturdyref_cache.items[0];
    entry.generation += 1;
    try std.testing.expectError(error.SturdyrefGenerationNotIssued, session.audit.check(&s));
    // Restored so the teardown audit sees a whole session.
    entry.generation -= 1;
}

test "in-flight enliven dedup tracks and clears the outstanding answer" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    try std.testing.expectEqual(@as(?model.AnswerPosition, null), s.pendingEnlivenAnswer("a"));
    try s.notePendingEnliven("a", .from(5));
    try std.testing.expectEqual(@as(?model.AnswerPosition, .from(5)), s.pendingEnlivenAnswer("a"));
    try std.testing.expectEqualStrings("a", s.pendingEnlivenSwissnum(.from(5)).?);

    // Idempotent: a second note for the same swissnum keeps the first answer.
    try s.notePendingEnliven("a", .from(99));
    try std.testing.expectEqual(@as(?model.AnswerPosition, .from(5)), s.pendingEnlivenAnswer("a"));
    try std.testing.expectEqualStrings("a", s.pendingEnlivenSwissnum(.from(5)).?);

    s.finishPendingEnliven("a");
    try std.testing.expectEqual(@as(?model.AnswerPosition, null), s.pendingEnlivenAnswer("a"));
    try std.testing.expectEqual(@as(?[]const u8, null), s.pendingEnlivenSwissnum(.from(5)));
}

test "in-flight enliven indexes reject an answer-position collision" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.notePendingEnliven("first", .from(5));
    try std.testing.expectError(
        error.AnswerAlreadyPending,
        s.notePendingEnliven("second", .from(5)),
    );
    try std.testing.expectEqual(@as(?model.AnswerPosition, .from(5)), s.pendingEnlivenAnswer("first"));
    try std.testing.expectEqual(@as(?model.AnswerPosition, null), s.pendingEnlivenAnswer("second"));
    try std.testing.expectEqualStrings("first", s.pendingEnlivenSwissnum(.from(5)).?);
}

test "in-flight enliven registration is failure-atomic across both indexes" {
    var observed_failures: usize = 0;
    // Cache-return capacity is part of the same pre-commit transaction as the
    // two pending indexes, so exercise every allocation edge plus one success.
    for (0..6) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var s = session.Session.init(failing.allocator());
        defer s.deinit();

        s.notePendingEnliven("owned-after-success", .from(17)) catch |err| switch (err) {
            error.OutOfMemory => observed_failures += 1,
            error.AnswerAlreadyPending => unreachable,
        };
        if (s.pendingEnlivenAnswer("owned-after-success") != null)
            s.finishPendingEnliven("owned-after-success");

        try std.testing.expectEqual(@as(usize, 0), s.pending_enlivens.count());
        try std.testing.expectEqual(@as(usize, 0), s.pending_enliven_by_answer.count());
    }
    try std.testing.expectEqual(@as(usize, 5), observed_failures);
}

test "fulfilled enliven settlement allocates nothing after registration" {
    // Registration consumes the next five allocation attempts. If settlement
    // tries a sixth, the allocator refuses and the test fails or traps;
    // moving the pending swissnum into its reserved cache row must be a commit.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var s = session.Session.init(failing.allocator());
    defer s.deinit();

    try s.registerImport(.from(23));
    failing.fail_index = failing.alloc_index + 5;
    try s.notePendingEnliven("reserved", .from(19));
    s.settlePendingEnlivenIntoCache("reserved", .{
        .import_position = .from(23),
        .kind = .object,
    });

    const cached = s.sturdyrefCacheLookup("reserved") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 23), cached.far.import_position.int());
}

test "concurrent enlivenments reserve every eventual cache row before settlement" {
    for ([_]usize{ 0, 3, 32, 256 }) |cap| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var s = session.Session.initWith(failing.allocator(), .{
            .limits = .{ .max_sturdyref_cache_entries = cap },
        });
        defer s.deinit();

        for (1..65) |position| try s.registerImport(.from(position));
        var names: [64][2]u8 = undefined;
        for (&names, 0..) |*name, i| {
            name.* = .{ @intCast(i), 0 };
            try s.notePendingEnliven(name, .from(i));
        }
        // No allocation is possible once the peer's replies start arriving.
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        for (&names, 0..) |*name, i| {
            s.settlePendingEnlivenIntoCache(name, .{
                .import_position = .from(i + 1),
                .kind = .object,
            });
        }

        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@min(cap, names.len), s.sturdyref_cache.items.len);
        try std.testing.expectEqual(@as(usize, 0), s.pending_enlivens.count());
        try std.testing.expectEqual(@as(usize, 0), s.pending_enliven_by_answer.count());
        for (&names, 0..) |*name, i| {
            const cached = s.sturdyrefCacheLookup(name);
            if (i < names.len - @min(cap, names.len)) {
                try std.testing.expect(cached == null);
            } else {
                try std.testing.expectEqual(@as(u64, i + 1), cached.?.far.import_position.int());
            }
        }
    }
}

test "direct cache insertions preserve pending enliven reservations" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var s = session.Session.init(failing.allocator());
    defer s.deinit();

    for (1..65) |position| try s.registerImport(.from(position));
    for (100..228) |position| try s.registerImport(.from(position));
    var pending: [64][2]u8 = undefined;
    for (&pending, 0..) |*name, i| {
        name.* = .{ @intCast(i), 0 };
        try s.notePendingEnliven(name, .from(i));
    }
    // Direct insertions must not spend the capacity promised to those replies.
    for (0..128) |i| {
        const name = [_]u8{ @intCast(i), 1 };
        try s.cacheSturdyrefEnlivenment(&name, .{
            .import_position = .from(i + 100),
            .kind = .object,
        });
    }
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    for (&pending, 0..) |*name, i| {
        s.settlePendingEnlivenIntoCache(name, .{
            .import_position = .from(i + 1),
            .kind = .promise,
        });
        try std.testing.expectEqual(model.RefKind.promise, s.sturdyrefCacheLookup(name).?.far.kind);
    }
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 192), s.sturdyref_cache.items.len);
    try std.testing.expectEqual(@as(usize, 192), s.sturdyref_cache_index.count());
}

test "failed enliven reservations leave earlier replies settleable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, reserveConcurrentEnlivenments, .{});
}

test "sturdyref FIFO evicts in insertion order through dense row relocation, stale rows included" {
    for ([_]usize{ 1, 2, 3, 8, 32 }) |cap| {
        var s = session.Session.initWith(std.testing.allocator, .{
            .limits = .{ .max_sturdyref_cache_entries = cap },
        });
        defer s.deinit();
        var expected: std.ArrayList(usize) = .empty;
        defer expected.deinit(std.testing.allocator);
        var retired: std.DynamicBitSetUnmanaged = try .initEmpty(std.testing.allocator, 128);
        defer retired.deinit(std.testing.allocator);
        var names: [128][1]u8 = undefined;
        for (&names, 0..) |*name, step| {
            name.* = .{@intCast(step)};
            // A retired import's row stays in the FIFO, a miss in its slot.
            if (step != 0 and step % 3 == 0) {
                const victim = expected.items[(step / 3) % expected.items.len];
                if (!retired.isSet(victim)) {
                    try s.recordSend(.{ .gc_export = .{ .positions = &.{victim + 1}, .deltas = &.{1} } });
                    retired.set(victim);
                }
            }
            if (expected.items.len == cap) _ = expected.orderedRemove(0);
            try expected.append(std.testing.allocator, step);
            try s.registerImport(.from(step + 1));
            try s.cacheSturdyrefEnlivenment(name, .{
                .import_position = .from(step + 1),
                .kind = .object,
            });
            try std.testing.expectEqual(expected.items.len, s.sturdyref_cache.items.len);
            for (names[0 .. step + 1], 0..) |*prior, value| {
                const live = std.mem.findScalar(usize, expected.items, value) != null and !retired.isSet(value);
                const cached = s.sturdyrefCacheLookup(prior);
                try std.testing.expectEqual(live, cached != null);
                if (cached) |entry| try std.testing.expectEqual(value + 1, entry.far.import_position.int());
            }
        }
    }
}

fn reserveConcurrentEnlivenments(allocator: std.mem.Allocator) !void {
    var s = session.Session.init(allocator);
    defer s.deinit();
    for (1..33) |position| try s.registerImport(.from(position));
    var names: [32][1]u8 = undefined;
    var registered: usize = 0;
    // Even if either cache structure or pending index cannot grow, every
    // admitted reply still owns its reservation and swissnum.
    defer for (names[0..registered], 0..) |*name, i| {
        s.settlePendingEnlivenIntoCache(name, .{
            .import_position = .from(i + 1),
            .kind = .object,
        });
    };
    for (&names, 0..) |*name, i| {
        name.* = .{@intCast(i)};
        s.notePendingEnliven(name, .from(i)) catch |err| {
            try std.testing.expect(s.pendingEnlivenAnswer(name) == null);
            try std.testing.expect(s.pendingEnlivenSwissnum(.from(i)) == null);
            try std.testing.expectEqual(registered, s.pending_enlivens.count());
            try std.testing.expectEqual(registered, s.pending_enliven_by_answer.count());
            return err;
        };
        registered += 1;
    }
}

test "checkEnlivenPreconditions rejects non-negotiated and non-open sessions" {
    const allocator = std.testing.allocator;

    var not_negotiated = session.Session.initWith(allocator, .{
        .captp_version = model.CaptpVersion.next,
        .features = model.FeatureSet{},
    });
    defer not_negotiated.deinit();
    try std.testing.expectError(
        sturdyref.Error.SturdyrefsNotNegotiated,
        sturdyref.checkEnlivenPreconditions(&not_negotiated),
    );

    var negotiating = session.Session.initNegotiating(allocator);
    defer negotiating.deinit();
    try std.testing.expectError(
        sturdyref.Error.SessionNotOpen,
        sturdyref.checkEnlivenPreconditions(&negotiating),
    );

    var open = session.Session.init(allocator);
    defer open.deinit();
    try sturdyref.checkEnlivenPreconditions(&open);
}

test "sturdyrefCacheHit reconstructs the far reference with kind preserved" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    try std.testing.expect(sturdyref.sturdyrefCacheHit(&s, "alpha") == null);

    try s.registerImport(.from(12));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(12), .kind = .promise });
    const hit = sturdyref.sturdyrefCacheHit(&s, "alpha") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(hit == .far);
    try std.testing.expectEqual(@as(u64, 12), hit.far.import_position.int());
    try std.testing.expectEqual(model.RefKind.promise, hit.far.kind);
}

test "prepareEnliven issues a fresh bootstrap-fetch on a cache miss and marks it in-flight" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    const start = try sturdyref.prepareEnliven(allocator, &s, "swiss");
    try std.testing.expect(start == .fresh);
    defer model.freeMessage(allocator, start.fresh.message);

    const deliver = start.fresh.message.deliver;
    try std.testing.expect(deliver.target == .far);
    try std.testing.expectEqual(session.bootstrap_position, deliver.target.far.import_position.int());
    try std.testing.expectEqualStrings("fetch", deliver.args[0].symbol);
    try std.testing.expectEqualStrings("swiss", deliver.args[1].bytes);
    try std.testing.expectEqual(@as(?model.AnswerPosition, start.fresh.answer.position), s.pendingEnlivenAnswer("swiss"));
}

test "prepareEnliven short-circuits a cached enlivenment without wire traffic" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    try s.registerImport(.from(4));
    try s.cacheSturdyrefEnlivenment("swiss", .{ .import_position = .from(4), .kind = .object });
    const start = try sturdyref.prepareEnliven(allocator, &s, "swiss");
    try std.testing.expect(start == .cached);
    try std.testing.expectEqual(@as(u64, 4), start.cached.far.import_position.int());
    // No fetch was issued, so nothing is marked in-flight.
    try std.testing.expectEqual(@as(?model.AnswerPosition, null), s.pendingEnlivenAnswer("swiss"));
}

test "prepareEnliven collapses a concurrent enliven onto the in-flight answer" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    const first = try sturdyref.prepareEnliven(allocator, &s, "swiss");
    try std.testing.expect(first == .fresh);
    defer model.freeMessage(allocator, first.fresh.message);

    const second = try sturdyref.prepareEnliven(allocator, &s, "swiss");
    try std.testing.expect(second == .in_flight);
    try std.testing.expectEqual(first.fresh.answer, second.in_flight);
}

test "recordEnlivenment caches a fulfilled far reference and clears the in-flight marker" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    try s.registerImport(.from(6));
    try s.notePendingEnliven("swiss", .from(9));
    const reference = try sturdyref.recordEnlivenment(allocator, &s, "swiss", .{
        .fulfilled = .{ .far = .{ .import_position = .from(6), .kind = .promise } },
    });
    model.freeReference(allocator, reference);

    try std.testing.expectEqual(@as(?model.AnswerPosition, null), s.pendingEnlivenAnswer("swiss"));
    const cached = s.sturdyrefCacheLookup("swiss") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 6), cached.far.import_position.int());
    try std.testing.expectEqual(model.RefKind.promise, cached.far.kind);
}

test "recordEnlivenment fails loud on a broken settlement and clears the marker" {
    const allocator = std.testing.allocator;
    var s = session.Session.init(allocator);
    defer s.deinit();

    try s.notePendingEnliven("swiss", .from(9));
    try std.testing.expectError(sturdyref.Error.EnlivenmentBroke, sturdyref.recordEnlivenment(
        allocator,
        &s,
        "swiss",
        .{ .broken = try allocator.dupe(u8, "unknown swissnum") },
    ));
    // The marker is cleared even on failure, and nothing is cached.
    try std.testing.expectEqual(@as(?model.AnswerPosition, null), s.pendingEnlivenAnswer("swiss"));
    try std.testing.expect(s.sturdyrefCacheLookup("swiss") == null);
}

test "enliven round-trips over the wire, then a repeat enliven hits the cache" {
    const allocator = std.testing.allocator;
    var p1 = engine.Peer.init(allocator);
    defer p1.deinit();
    var p2 = engine.Peer.init(allocator);
    defer p2.deinit();

    // p1 addresses p2's bootstrap (import 0), always reachable on an open
    // session, no explicit import needed; p2 holds it as export 0.
    try p2.session_state.registerExport(.from(session.bootstrap_position));
    // Register the cap the enliven looks up so the runtime's auto-serve fulfills
    // the inbound bootstrap-fetch. p2 exports it; p1 imports it at the same id.
    const cap_export = try p2.registerBootstrapCap("swiss");

    const ref = "swiss";
    const start = try sturdyref.prepareEnliven(allocator, &p1.session_state, ref);
    try std.testing.expect(start == .fresh);
    const answer_position = start.fresh.answer.position;
    const resolver_export = start.fresh.resolver_export;
    try p1.send(start.fresh.message);
    try std.testing.expectEqual(engine.StepOutcome.progress, try p1.step());
    try p2.feedOwned(p1.takeOutbound().?);
    // This step dispatches the inbound fetch: it surfaces the deliver event AND
    // enqueues the synthesized resolve onto p2's pending_send.
    try std.testing.expectEqual(engine.StepOutcome.progress, try p2.step());
    {
        var fetch_event = p2.pollEvent().?;
        fetch_event.deinit();
    }

    // A subsequent step encodes the auto-served resolve onto the outbound queue.
    try std.testing.expectEqual(engine.StepOutcome.progress, try p2.step());
    try p1.feedOwned(p2.takeOutbound().?);
    try std.testing.expectEqual(engine.StepOutcome.progress, try p1.step());

    var resolve_event = p1.pollEvent() orelse return error.MissingResolve;
    defer resolve_event.deinit();
    try std.testing.expectEqual(engine.EventKind.deliver, resolve_event.kind());

    const resolver_release = p2.takeOutbound() orelse return error.MissingResolverRelease;
    try p1.feedOwned(resolver_release);
    try std.testing.expectEqual(engine.StepOutcome.progress, try p1.step());
    var release_event = p1.pollEvent() orelse return error.MissingResolverReleaseEvent;
    defer release_event.deinit();
    try std.testing.expectEqual(engine.EventKind.gc_export, release_event.kind());
    const msg = try resolve_event.decodeOwned(allocator);
    const match = try fetch.tryMatchFetchOutcome(allocator, resolver_export, answer_position, msg);
    try std.testing.expect(match == .settled);

    // The auto-serve fulfills with the cap p2 registered for "swiss" (its
    // export); the codec's perspective flip lands it on p1 as a far import of
    // that export, which `recordEnlivenment` caches.
    const enlivened = try sturdyref.recordEnlivenment(allocator, &p1.session_state, ref, match.settled);
    defer model.freeReference(allocator, enlivened);
    try std.testing.expectEqual(cap_export, enlivened.far.import_position.int());
    try std.testing.expectEqual(@as(?model.AnswerPosition, null), p1.session_state.pendingEnlivenAnswer("swiss"));

    // A repeat enliven short-circuits to the cached reference, no wire traffic.
    const cached = try sturdyref.prepareEnliven(allocator, &p1.session_state, ref);
    try std.testing.expect(cached == .cached);
    try std.testing.expectEqual(cap_export, cached.cached.far.import_position.int());
    try std.testing.expectEqual(model.RefKind.object, cached.cached.far.kind);

    // Introduce that same export through an ordinary deliver on the same
    // session. The receiver must recognize the direct reference and the
    // sturdyref-enlivened reference as the same import, rather than minting a
    // path-shaped identity for either one.
    try p1.session_state.registerExport(.from(9));
    try p2.session_state.registerImport(.from(9));
    try p2.sendBorrowed(.{ .deliver = .{
        .target = .{ .far = model.FarRef.object(9) },
        .args = &.{.{ .reference = .{ .near = model.NearRef.object(cap_export) } }},
    } });
    try std.testing.expectEqual(engine.StepOutcome.progress, try p2.step());
    try p1.feedOwned(p2.takeOutbound().?);
    try std.testing.expectEqual(engine.StepOutcome.progress, try p1.step());
    var direct_event = p1.pollEvent().?;
    defer direct_event.deinit();
    const direct_message = try direct_event.decodeOwned(allocator);
    defer model.freeMessage(allocator, direct_message);
    const direct = direct_message.deliver.args[0].reference;

    // Repeated enlivenment and a direct introduction therefore agree within
    // one session. A three-party path can still introduce a node token, so
    // arbitrary-path Pass Invariant Equality remains a separate boundary.
    try std.testing.expect(model.referencesStructurallyEqual(enlivened, cached.cached));
    try std.testing.expect(model.referencesStructurallyEqual(enlivened, direct));
}
