//! Inline tests under the first-party Zig trees run only when a test root
//! reaches their file. A root is a file in `roots` that its build file
//! registers as a test compilation. A file is reached when a root, or a file a
//! root reaches, discards its import in a `test` or `comptime` block, as
//! `_ = name;` for a `const name = @import("path")` or as `_ = @import("path");`.
//! A file with tests that nothing reaches passes by never running.

const std = @import("std");
const appendViolation = @import("violation_log.zig").appendViolation;
const blankComments = @import("text_match.zig").blankComments;
const source_tree = @import("source_tree.zig");
const test_wiring = @import("test_wiring.zig");

const Root = struct {
    /// The root file of a test compilation.
    path: []const u8,
    /// The build file that registers it.
    registrar: []const u8,
};

const roots = [_]Root{
    .{ .path = "cli/test_api.zig", .registrar = "tools/build/cli.zig" },
    .{ .path = "tools/check/cli_doc_main.zig", .registrar = "tools/build/cli.zig" },
    .{ .path = "apps/accountability-on-glowcap/zig/three_party_test.zig", .registrar = "tools/build/apps_demos.zig" },
    .{ .path = "apps/tasks/zig/board_test.zig", .registrar = "tools/build/apps_demos.zig" },
    .{ .path = "apps/rooms/clients/zig/client.zig", .registrar = "tools/build/rooms.zig" },
    .{ .path = "tools/ab/compare.zig", .registrar = "tools/build/bench.zig" },
    .{ .path = "tools/build/build_steps_doc.zig", .registrar = "build.zig" },
    .{ .path = "tools/build/install_if_changed.zig", .registrar = "tools/build/archives.zig" },
    .{ .path = "tools/build/shard.zig", .registrar = "tools/build/gates.zig" },
    .{ .path = "tools/check/arch_std.zig", .registrar = "tools/check/arch_check.zig" },
    .{ .path = "tools/check/doc_impact.zig", .registrar = "tools/build/doc_impact.zig" },
    .{ .path = "tools/check/site_output.zig", .registrar = "tools/build/site.zig" },
    .{ .path = "tools/check/source_check.zig", .registrar = "tools/build/gates.zig" },
    .{ .path = "tools/check/toolchain_present.zig", .registrar = "tools/build/toolchain.zig" },
    .{ .path = "tools/gen/agent_index.zig", .registrar = "tools/build/agent_index.zig" },
    .{ .path = "tools/gen/binding/omissions.zig", .registrar = "tools/build/gen.zig" },
    .{ .path = "tools/gen/dependencies.zig", .registrar = "tools/build/dependencies.zig" },
    .{ .path = "tools/gen/doc_values.zig", .registrar = "tools/build/doc_values.zig" },
    .{ .path = "tools/gen/product_manifest.zig", .registrar = "tools/build/release/stage.zig" },
    .{ .path = "tools/gen/rooms_protocol.zig", .registrar = "tools/build/gen.zig" },
    .{ .path = "tools/interface/generate.zig", .registrar = "tools/build/gen.zig" },
    .{ .path = "tools/profile/report.zig", .registrar = "tools/build/profile.zig" },
};

const trees = [_][]const u8{ "cli", "tools", "apps", "bench", "examples", "interop", "conformance" };

/// `checkCheckerTests` holds the checks' own modules.
const held_elsewhere = "tools/check/source_check/";

const Sources = std.StringHashMapUnmanaged([]u8);

const Collect = struct {
    arena: std.mem.Allocator,
    sources: *Sources,

    fn visit(self: Collect, path: []const u8, contents: []u8) std.mem.Allocator.Error!void {
        if (std.mem.startsWith(u8, path, held_elsewhere)) return;
        const copy = try self.arena.dupe(u8, contents);
        // A commented-out line wires nothing.
        blankComments(copy);
        try self.sources.put(self.arena, try self.arena.dupe(u8, path), copy);
    }
};

pub fn checkInlineTests(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sources: Sources = .empty;
    for (trees) |tree| {
        try source_tree.visitSourceFiles(io, gpa, root, violations, "inline test wiring", tree, &source_tree.isZigPath, Collect{ .arena = arena, .sources = &sources }, Collect.visit);
    }

    var paths: [roots.len][]const u8 = undefined;
    for (roots, 0..) |row, i| {
        paths[i] = row.path;
        if (!sources.contains(row.path)) try appendViolation(gpa, violations, "{s}: listed in inline_tests.zig as a test root but is not a first-party Zig file", .{row.path});
        const registrar = root.readFileAlloc(io, row.registrar, arena, .limited(source_tree.source_read_limit)) catch |err| {
            try appendViolation(gpa, violations, "{s}: cannot be read to confirm the test root {s} ({s})", .{ row.registrar, row.path, @errorName(err) });
            continue;
        };
        blankComments(registrar);
        if (std.mem.find(u8, registrar, row.path) == null) try appendViolation(
            gpa,
            violations,
            "{s}: does not name the test root {s} that inline_tests.zig lists, so the root registers no test compilation",
            .{ row.registrar, row.path },
        );
    }

    var dark: std.ArrayList([]const u8) = .empty;
    try unreached(arena, &sources, &paths, &dark);
    for (dark.items) |path| try appendViolation(
        gpa,
        violations,
        "{s}: declares tests no test root reaches, so they never run; name it in a `test` or `comptime` block of {s}, or list a new root in inline_tests.zig",
        .{ path, nearestRoot(path) },
    );
}

/// The paths in `sources` that declare a test and that no root in `root_paths`
/// reaches, sorted.
fn unreached(
    arena: std.mem.Allocator,
    sources: *const Sources,
    root_paths: []const []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    for (root_paths) |path| {
        try seen.put(arena, path, {});
        try queue.append(arena, path);
    }
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const path = queue.items[next];
        const source = sources.get(path) orelse continue;
        const base = std.Io.Dir.path.dirname(path) orelse "";
        for ([_][]const u8{ "\ntest {\n", "\ncomptime {\n" }) |open| {
            var rest: []const u8 = source;
            while (test_wiring.blockAfter(rest, open)) |block| {
                rest = rest[@intFromPtr(block.ptr) - @intFromPtr(rest.ptr) + block.len ..];
                var lines = std.mem.splitScalar(u8, block, '\n');
                while (lines.next()) |line| {
                    const target = namedImport(source, line) orelse continue;
                    const resolved = try std.Io.Dir.path.resolve(arena, &.{ base, target });
                    if (!sources.contains(resolved) or seen.contains(resolved)) continue;
                    try seen.put(arena, resolved, {});
                    try queue.append(arena, resolved);
                }
            }
        }
    }
    var it = sources.iterator();
    while (it.next()) |entry| {
        if (!seen.contains(entry.key_ptr.*) and test_wiring.declaresTest(entry.value_ptr.*)) try out.append(arena, entry.key_ptr.*);
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
}

fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

/// The import path a block line discards: `_ = @import("path");`, or
/// `_ = name;` for a `const name = @import("path");` in `source`.
fn namedImport(source: []const u8, line: []const u8) ?[]const u8 {
    const code = std.mem.trim(u8, line, " \t\r");
    if (!std.mem.startsWith(u8, code, "_ = ") or !std.mem.endsWith(u8, code, ";")) return null;
    const expression = code["_ = ".len .. code.len - 1];
    if (importPath(expression)) |path| return path;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |declared| {
        const text = std.mem.trimStart(u8, std.mem.trim(u8, declared, " \t\r"), "pub ");
        if (!std.mem.startsWith(u8, text, "const ")) continue;
        const equals = std.mem.find(u8, text, " = ") orelse continue;
        if (!std.mem.eql(u8, text["const ".len..equals], expression)) continue;
        const value = text[equals + " = ".len ..];
        return importPath(value[0 .. std.mem.findScalar(u8, value, ';') orelse value.len]);
    }
    return null;
}

/// The path in `@import("path.zig")`, or null for another expression.
fn importPath(expression: []const u8) ?[]const u8 {
    const open = "@import(\"";
    if (!std.mem.startsWith(u8, expression, open) or !std.mem.endsWith(u8, expression, "\")")) return null;
    const path = expression[open.len .. expression.len - 2];
    return if (std.mem.endsWith(u8, path, ".zig")) path else null;
}

/// The listed root sharing the most leading directories with `path`.
fn nearestRoot(path: []const u8) []const u8 {
    var best: []const u8 = roots[0].path;
    var best_shared: usize = 0;
    for (roots) |row| {
        const shared = sharedDirectories(path, row.path);
        if (shared > best_shared) {
            best = row.path;
            best_shared = shared;
        }
    }
    return best;
}

fn sharedDirectories(a: []const u8, b: []const u8) usize {
    var left = std.mem.splitScalar(u8, a, '/');
    var right = std.mem.splitScalar(u8, b, '/');
    var shared: usize = 0;
    while (left.next()) |x| {
        const y = right.next() orelse break;
        if (left.peek() == null or right.peek() == null or !std.mem.eql(u8, x, y)) break;
        shared += 1;
    }
    return shared;
}

fn probe(arena: std.mem.Allocator, files: []const [2][]const u8, root_paths: []const []const u8) ![]const []const u8 {
    var sources: Sources = .empty;
    for (files) |file| {
        const copy = try arena.dupe(u8, file[1]);
        blankComments(copy);
        try sources.put(arena, file[0], copy);
    }
    var out: std.ArrayList([]const u8) = .empty;
    try unreached(arena, &sources, root_paths, &out);
    return out.items;
}

test "a file with tests no root reaches is flagged and a named one is not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const dark = try probe(arena_state.allocator(), &.{
        .{ "t/root.zig", "const named = @import(\"named.zig\");\ntest {\n    _ = named;\n    _ = @import(\"direct.zig\");\n}\n" },
        .{ "t/named.zig", "test \"n\" {\n}\n" },
        .{ "t/direct.zig", "test \"d\" {\n}\n" },
        .{ "t/lonely.zig", "test \"l\" {\n}\n" },
        .{ "t/helper.zig", "pub const x = 1;\n" },
    }, &.{"t/root.zig"});
    try std.testing.expectEqual(@as(usize, 1), dark.len);
    try std.testing.expectEqualStrings("t/lonely.zig", dark[0]);
}

test "reach follows a comptime block and a chain of named files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const dark = try probe(arena_state.allocator(), &.{
        .{ "r/root.zig", "const mid = @import(\"sub/mid.zig\");\ncomptime {\n    _ = mid;\n}\n" },
        .{ "r/sub/mid.zig", "pub const leaf = @import(\"leaf.zig\");\ntest {\n    _ = leaf;\n}\n" },
        .{ "r/sub/leaf.zig", "const deep = @import(\"../deep.zig\");\ntest {\n    _ = deep;\n}\n" },
        .{ "r/deep.zig", "test \"deep\" {\n}\n" },
    }, &.{"r/root.zig"});
    try std.testing.expectEqual(@as(usize, 0), dark.len);
}

test "a commented-out line wires nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const dark = try probe(arena_state.allocator(), &.{
        .{ "c/root.zig", "const off = @import(\"off.zig\");\ntest {\n    // _ = off;\n    // _ = @import(\"off.zig\");\n}\n" },
        .{ "c/off.zig", "test \"o\" {\n}\n" },
    }, &.{"c/root.zig"});
    try std.testing.expectEqual(@as(usize, 1), dark.len);
    try std.testing.expectEqualStrings("c/off.zig", dark[0]);
}

test "a build file names a root only outside its comments" {
    var text = "// \"tools/x/root.zig\"\n".*;
    blankComments(&text);
    try std.testing.expect(std.mem.find(u8, &text, "tools/x/root.zig") == null);
    var live = ".root_source_file = b.path(\"tools/x/root.zig\"), // runs\n".*;
    blankComments(&live);
    try std.testing.expect(std.mem.find(u8, &live, "tools/x/root.zig") != null);
}

test "the nearest root shares the most leading directories" {
    try std.testing.expectEqualStrings("tools/interface/generate.zig", nearestRoot("tools/interface/other.zig"));
    try std.testing.expectEqualStrings("cli/test_api.zig", nearestRoot("cli/mcp/mod.zig"));
}
