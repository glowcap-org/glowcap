//! Sturdyref cache entries across import lifetimes (ADR-0007): an entry hits
//! only while the import row it named keeps that lifetime, so a retire, a
//! reused position, an overwrite, or a restart of the generation count each
//! leaves exactly the entries it should hitting.

const std = @import("std");
const glowcap = @import("glowcap");

const model = glowcap.ocapn.model;
const session = glowcap.ocapn.session;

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

test "overwriting one of two swissnums naming an import leaves the other hitting it" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.registerImport(.from(7));
    try s.registerImport(.from(9));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(7), .kind = .object });
    try s.cacheSturdyrefEnlivenment("alias", .{ .import_position = .from(7), .kind = .object });
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(9), .kind = .object });
    try std.testing.expectEqual(@as(u64, 9), s.sturdyrefCacheLookup("alpha").?.far.import_position.int());
    try std.testing.expectEqual(@as(u64, 7), s.sturdyrefCacheLookup("alias").?.far.import_position.int());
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

test "a pending enliven settles after a restart into the row it reserved" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var s = session.Session.init(failing.allocator());
    defer s.deinit();

    for (1..4) |position| try s.registerImport(.from(position));
    try s.cacheSturdyrefEnlivenment("one", .{ .import_position = .from(1), .kind = .object });
    try s.notePendingEnliven("pending", .from(5));
    // Pointing "one" at an import no entry has named spends the last
    // generation: the count restarts, the cache empties, and nothing is written.
    s.sturdyref_generation = std.math.maxInt(u24);
    const borrowed = s.sturdyrefCacheLookup("one").?.swissnum;
    try s.cacheSturdyrefEnlivenment(borrowed, .{ .import_position = .from(2), .kind = .object });
    try std.testing.expectEqual(0, s.sturdyref_cache_index.removed);
    try std.testing.expectEqual(@as(usize, 0), s.sturdyref_cache.items.len);
    try std.testing.expect(s.sturdyrefCacheLookup("one") == null);

    // The restart kept the capacity the pending enliven reserved, so the
    // settle allocates nothing.
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    s.settlePendingEnlivenIntoCache("pending", .{ .import_position = .from(3), .kind = .object });
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(u64, 3), s.sturdyrefCacheLookup("pending").?.far.import_position.int());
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

test "the audit refuses an import row with a generation not yet issued" {
    var s = session.Session.init(std.testing.allocator);
    defer s.deinit();

    try s.registerImport(.from(7));
    try s.cacheSturdyrefEnlivenment("alpha", .{ .import_position = .from(7), .kind = .object });
    try session.audit.check(&s);

    s.imports.nameForSturdyrefCache(.from(7), s.sturdyref_generation + 1);
    try std.testing.expectError(error.ImportGenerationNotIssued, session.audit.check(&s));
    // Restored so the teardown audit sees a whole session.
    s.imports.nameForSturdyrefCache(.from(7), s.sturdyref_generation);
}
