//! `docs/rooms/acp-conformance.md` lists the Agent Client Protocol messages a
//! Rooms bot may speak to a harness's adapter in its one profile, `next`:
//! ACP v2 with proposals the protocol has not accepted. The schema and each
//! proposal's text are copied under `conformance/acp`, whose README names
//! the commit each file was copied from.
//!
//! Every method the pinned schema defines and every session update variant
//! needs a row. A row's fingerprint covers the
//! schema definitions of its item and every definition they reach, so moving
//! the pin fails exactly the rows whose shapes changed, a shared type
//! included, and names them for review.

const std = @import("std");
const adoption_table = @import("adoption_table.zig");
const violation_log = @import("../violation_log.zig");

const appendViolation = violation_log.appendViolation;
const Row = adoption_table.Row;
const fingerprint_len = adoption_table.fingerprint_len;

const label = "acp conformance";
const manifest_path = "docs/rooms/acp-conformance.md";
const steps_path = "docs/build-steps-apps.md";
const copied_root = "conformance/acp";
const provenance_path = copied_root ++ "/README.md";
const proposals_root = copied_root ++ "/proposals";
const profile = "next";
const profiles = [_][]const u8{profile};

/// The pinned schema. It holds the version's stable methods. The methods an
/// Agent offers only behind a feature flag are in an unstable schema that is
/// not copied here.
const schema_path = copied_root ++ "/schema/v2/schema.json";

const methods_table: adoption_table.Table = .{ .label = label, .item = "method", .manifest_path = manifest_path, .header = "| Method | Profile | State | Evidence | Decision | Text |", .profiles = &profiles, .per_profile = true, .name = codeName };
const updates_table: adoption_table.Table = .{ .label = label, .item = "update", .manifest_path = manifest_path, .header = "| Update | Profile | State | Evidence | Decision | Text |", .profiles = &profiles, .per_profile = true, .name = codeName };
const proposals_table: adoption_table.Table = .{ .label = label, .item = "proposal", .manifest_path = manifest_path, .header = "| Proposal | Profile | State | Evidence | Decision | Text |", .profiles = &profiles, .per_profile = true, .name = codeName };

/// One item of a pinned schema and the fingerprint of its text.
const Item = struct {
    name: []const u8,
    fingerprint: [fingerprint_len]u8,
};

pub fn checkManifest(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const manifest = root.readFileAlloc(io, manifest_path, arena, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, manifest_path, @errorName(err) });
        return;
    };
    const steps = root.readFileAlloc(io, steps_path, arena, .limited(2 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, steps_path, @errorName(err) });
        return;
    };
    const method_rows = try adoption_table.parseRows(arena, gpa, violations, methods_table, manifest);
    const update_rows = try adoption_table.parseRows(arena, gpa, violations, updates_table, manifest);
    const proposal_rows = try adoption_table.parseRows(arena, gpa, violations, proposals_table, manifest);

    pinned: {
        const schema = readJson(io, arena, root, schema_path) catch |err| {
            try missing(gpa, violations, schema_path, err);
            break :pinned;
        };
        const defs = objectAt(schema, "$defs") orelse {
            try appendViolation(gpa, violations, "{s}: {s} has no `$defs` object", .{ label, schema_path });
            break :pinned;
        };
        try holdRefs(arena, gpa, violations, schema_path, defs);
        const methods = try schemaMethods(arena, defs);
        const updates = try schemaUpdates(arena, defs);
        try holdItems(gpa, violations, methods_table, schema_path, methods, method_rows);
        try holdItems(gpa, violations, updates_table, schema_path, updates, update_rows);
    }
    const proposals = try vendoredProposals(io, arena, root);
    try holdItems(gpa, violations, proposals_table, proposals_root, proposals, proposal_rows);
    try holdProvenance(io, arena, gpa, root, violations);
    try adoption_table.holdRows(io, gpa, root, violations, methods_table, method_rows, steps);
    try adoption_table.holdRows(io, gpa, root, violations, updates_table, update_rows, steps);
    try adoption_table.holdRows(io, gpa, root, violations, proposals_table, proposal_rows, steps);
}

/// The README beside the copied files names the commit each one was copied
/// from, in a row `| <path> | <40-character commit> |`, and names no file
/// the directory lacks.
fn holdProvenance(
    io: std.Io,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const readme = root.readFileAlloc(io, provenance_path, arena, .limited(1 << 16)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, provenance_path, @errorName(err) });
        return;
    };
    var dir = try root.openDir(io, copied_root, .{ .iterate = true });
    defer dir.close(io);
    var named: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, readme, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "| `")) continue;
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, line, "| \r"), '|');
        const file = try codeName(arena, cells.next() orelse continue);
        const commit = try codeName(arena, cells.next() orelse "");
        if (commit.len != 40 or !isLowerHex(commit)) {
            try appendViolation(gpa, violations, "{s}: {s} names `{s}` without the 40-character commit it was copied from", .{ label, provenance_path, file });
        }
        dir.access(io, file, .{}) catch {
            try appendViolation(gpa, violations, "{s}: {s} names `{s}`, which {s} does not hold", .{ label, provenance_path, file, copied_root });
        };
        try named.append(arena, file);
    }
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or std.mem.eql(u8, entry.path, "README.md")) continue;
        for (named.items) |file| {
            if (std.mem.eql(u8, file, entry.path)) break;
        } else {
            try appendViolation(gpa, violations, "{s}: {s} does not name the commit `{s}` was copied from", .{ label, provenance_path, entry.path });
        }
    }
}

fn isLowerHex(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

fn missing(gpa: std.mem.Allocator, violations: *std.ArrayList([]const u8), path: []const u8, err: anyerror) !void {
    if (err == error.FileNotFound) {
        try appendViolation(gpa, violations, "{s}: {s} is missing, so {s} cannot be held to it", .{ label, path, manifest_path });
    } else {
        try appendViolation(gpa, violations, "{s}: failed to read {s} with {s}", .{ label, path, @errorName(err) });
    }
}

/// Every item of one kind that `source` holds has a row whose text matches,
/// and every row names an item.
fn holdItems(
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    table: adoption_table.Table,
    source: []const u8,
    items: []const Item,
    rows: []const Row,
) !void {
    const kind = table.item;
    for (items) |item| {
        var found = false;
        for (rows) |row| {
            if (!std.mem.eql(u8, row.name, item.name)) continue;
            found = true;
            if (std.mem.eql(u8, row.fingerprint, "removed")) {
                try appendViolation(gpa, violations, "{s}: {s} `{s}` ({s}) is marked removed but {s} has it", .{ label, kind, row.name, row.profile, source });
            } else if (!std.mem.eql(u8, row.fingerprint, &item.fingerprint)) {
                try appendViolation(gpa, violations, "{s}: {s} `{s}` ({s}) text moved: manifest {s}, pin {s}, review the change and update the row", .{ label, kind, row.name, row.profile, row.fingerprint, item.fingerprint });
            }
        }
        if (!found) {
            try appendViolation(gpa, violations, "{s}: {s} has {s} `{s}` and the manifest has no row", .{ label, source, kind, item.name });
        }
    }
    for (rows) |row| {
        if (std.mem.eql(u8, row.fingerprint, "removed")) continue;
        for (items) |item| {
            if (std.mem.eql(u8, item.name, row.name)) break;
        } else {
            try appendViolation(gpa, violations, "{s}: {s} row `{s}` ({s}) names nothing {s} has", .{ label, kind, row.name, row.profile, source });
        }
    }
}

fn readJson(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir, path: []const u8) !std.json.Value {
    const bytes = try root.readFileAlloc(io, path, arena, .limited(16 << 20));
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

fn objectAt(value: std.json.Value, key: []const u8) ?std.json.ObjectMap {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .object) found.object else null;
}

fn stringAt(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .string) found.string else null;
}

/// Each method a definition names in its `x-method`. Its text is every
/// definition that names it, its request, response, or notification, and
/// what they reach.
fn schemaMethods(arena: std.mem.Allocator, defs: std.json.ObjectMap) ![]const Item {
    var methods: std.ArrayList([]const u8) = .empty;
    var it = defs.iterator();
    while (it.next()) |entry| {
        if (stringAt(entry.value_ptr.*, "x-method")) |method| try addName(arena, &methods, method);
    }
    var items: std.ArrayList(Item) = .empty;
    for (methods.items) |method| {
        var seeds: std.ArrayList([]const u8) = .empty;
        var defined = defs.iterator();
        while (defined.next()) |entry| {
            const named = stringAt(entry.value_ptr.*, "x-method") orelse continue;
            if (std.mem.eql(u8, named, method)) try seeds.append(arena, entry.key_ptr.*);
        }
        try items.append(arena, .{ .name = method, .fingerprint = try closure(arena, defs, seeds.items, null) });
    }
    return items.items;
}

/// Each variant of `SessionUpdate` that names its `sessionUpdate` value. In
/// version 2 one variant names none, and it holds both an Agent's own updates
/// and variants a later version adds. A variant's text is the variant and
/// what it reaches.
fn schemaUpdates(arena: std.mem.Allocator, defs: std.json.ObjectMap) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    const union_def = defs.get("SessionUpdate") orelse return items.items;
    const variants = for ([_][]const u8{ "oneOf", "anyOf" }) |key| {
        if (union_def == .object) if (union_def.object.get(key)) |found| if (found == .array) break found.array.items;
    } else return items.items;
    for (variants) |variant| {
        const properties = objectAt(variant, "properties") orelse continue;
        const tag = properties.get("sessionUpdate") orelse continue;
        const name = stringAt(tag, "const") orelse continue;
        try items.append(arena, .{ .name = name, .fingerprint = try closure(arena, defs, &.{}, variant) });
    }
    return items.items;
}

/// The proposals vendored beside the pin, each file named for its proposal.
fn vendoredProposals(io: std.Io, arena: std.mem.Allocator, root: std.Io.Dir) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    var dir = root.openDir(io, proposals_root, .{ .iterate = true }) catch |err| switch (err) {
        // tolerant: with no proposals directory there are no proposals, and
        // every proposal row then fails as naming nothing.
        error.FileNotFound => return items.items,
        else => |e| return e,
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".mdx")) continue;
        const bytes = try dir.readFileAlloc(io, entry.name, arena, .limited(1 << 20));
        const name = try arena.dupe(u8, entry.name[0 .. entry.name.len - ".mdx".len]);
        try items.append(arena, .{ .name = name, .fingerprint = adoption_table.fingerprint(bytes) });
    }
    return items.items;
}

/// Every `$ref` into `$defs` names a definition the schema has, so a
/// fingerprint never leaves out a definition the text reaches.
fn holdRefs(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
    defs: std.json.ObjectMap,
) !void {
    var reached: std.ArrayList([]const u8) = .empty;
    for (defs.values()) |def| try collectRefs(arena, def, &reached);
    for (reached.items) |name| {
        if (defs.get(name) == null) {
            try appendViolation(gpa, violations, "{s}: {s} refers to `{s}`, which its `$defs` does not hold", .{ label, path, name });
        }
    }
}

/// SHA-256 over `variant` when given, then each definition in `seeds` and
/// every definition a `$ref` reaches from them, in name order, each as its
/// name and its JSON.
fn closure(arena: std.mem.Allocator, defs: std.json.ObjectMap, seeds: []const []const u8, variant: ?std.json.Value) ![fingerprint_len]u8 {
    var reached: std.ArrayList([]const u8) = .empty;
    if (variant) |value| try collectRefs(arena, value, &reached);
    for (seeds) |seed| try addName(arena, &reached, seed);
    var next: usize = 0;
    while (next < reached.items.len) : (next += 1) {
        if (defs.get(reached.items[next])) |def| try collectRefs(arena, def, &reached);
    }
    std.mem.sort([]const u8, reached.items, {}, nameOrder);
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var hash = Sha256.init(.{});
    if (variant) |value| {
        hash.update("variant\n");
        hash.update(try std.json.Stringify.valueAlloc(arena, value, .{}));
        hash.update("\n");
    }
    for (reached.items) |name| {
        // `holdRefs` reports a reference to nothing.
        const def = defs.get(name) orelse continue;
        hash.update(name);
        hash.update("\n");
        hash.update(try std.json.Stringify.valueAlloc(arena, def, .{}));
        hash.update("\n");
    }
    return adoption_table.hexPrefix(hash.finalResult());
}

fn nameOrder(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn addName(arena: std.mem.Allocator, names: *std.ArrayList([]const u8), name: []const u8) !void {
    for (names.items) |known| if (std.mem.eql(u8, known, name)) return;
    try names.append(arena, name);
}

fn collectRefs(arena: std.mem.Allocator, value: std.json.Value, names: *std.ArrayList([]const u8)) !void {
    const prefix = "#/$defs/";
    switch (value) {
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "$ref") and entry.value_ptr.* == .string and std.mem.startsWith(u8, entry.value_ptr.string, prefix)) {
                    try addName(arena, names, entry.value_ptr.string[prefix.len..]);
                } else {
                    try collectRefs(arena, entry.value_ptr.*, names);
                }
            }
        },
        .array => |array| for (array.items) |item| try collectRefs(arena, item, names),
        else => {},
    }
}

/// A name cell's text: the code span or link text without its markup.
fn codeName(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    var text = std.mem.trim(u8, raw, " ");
    if (text.len > 0 and text[0] == '[') {
        if (std.mem.findLast(u8, text, "](")) |close| {
            if (text[text.len - 1] == ')') text = text[1..close];
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| if (c != '`') try out.append(arena, c);
    return out.items;
}

test "closure covers the seeds and every definition they reach, in name order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"$defs":{"A":{"x-method":"m","properties":{"b":{"$ref":"#/$defs/B"}}},"B":{"items":[{"$ref":"#/$defs/C"}]},"C":{"type":"string"},"D":{"type":"number"}}}
    , .{});
    const defs = objectAt(schema, "$defs").?;
    const whole = try closure(arena, defs, &.{"A"}, null);
    // D is reached by nothing, so changing it moves nothing.
    try defs.getPtr("D").?.object.put(arena, "type", .{ .string = "integer" });
    try std.testing.expectEqualStrings(&whole, &(try closure(arena, defs, &.{"A"}, null)));
    // C is reached through B, so changing it moves the method's text.
    try defs.getPtr("C").?.object.put(arena, "type", .{ .string = "integer" });
    try std.testing.expect(!std.mem.eql(u8, &whole, &(try closure(arena, defs, &.{"A"}, null))));
}

test "codeName reads a code span or a link" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("session/prompt", try codeName(arena, " `session/prompt` "));
    try std.testing.expectEqualStrings("prompt-delivery", try codeName(arena, "[`prompt-delivery`](https://example.org/pull/1)"));
}

test "holdItems names a missing, an extra, a moved, and a falsely removed row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var violations: std.ArrayList([]const u8) = .empty;
    const items = [_]Item{
        .{ .name = "initialize", .fingerprint = "aaaaaaaaaaaa".* },
        .{ .name = "session/new", .fingerprint = "bbbbbbbbbbbb".* },
        .{ .name = "session/prompt", .fingerprint = "cccccccccccc".* },
        .{ .name = "session/load", .fingerprint = "dddddddddddd".* },
    };
    const row: Row = .{ .name = "", .profile = profile, .state = "pending", .evidence = "none", .decision = "none", .fingerprint = "" };
    var initialize = row;
    initialize.name = "initialize";
    initialize.fingerprint = "aaaaaaaaaaaa";
    var moved = row;
    moved.name = "session/new";
    moved.fingerprint = "000000000000";
    var removed = row;
    removed.name = "session/prompt";
    removed.fingerprint = "removed";
    var extra = row;
    extra.name = "session/gone";
    extra.fingerprint = "eeeeeeeeeeee";
    const rows = [_]Row{ initialize, moved, removed, extra };
    try holdItems(arena, &violations, methods_table, schema_path, &items, &rows);

    const expected = [_][]const u8{
        "method `session/new` (next) text moved",
        "method `session/prompt` (next) is marked removed",
        "has method `session/load` and the manifest has no row",
        "method row `session/gone` (next) names nothing",
    };
    try std.testing.expectEqual(expected.len, violations.items.len);
    for (expected, violations.items) |want, got| {
        try std.testing.expect(std.mem.find(u8, got, want) != null);
    }
}
