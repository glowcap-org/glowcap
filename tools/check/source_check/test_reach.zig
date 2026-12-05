//! Inline tests run only when the build compiles their file for tests. The
//! build passes the root file of every test compilation it registers as a
//! `--test-root`. A file is reached when it is such a root, or when a reached
//! file discards its import in a top-level `test` or `comptime` block, directly
//! or under an `if`. Every first-party Zig file that declares a test must be
//! reached. The check therefore holds that each such file is wired from a test
//! root, where a condition around the wiring may select it per build option, as
//! the test layers do.
//!
//! A file declares a test when it holds a `test` declaration at any depth,
//! inside a container or a struct a function returns. Whether a generic
//! container is ever instantiated is the file's own business and outside this
//! rule. A top-level block whose body is only wiring is not a test of its own,
//! and any other statement, including a discard of a call's result, makes it
//! one. A wiring statement is `_ = @import("path.zig");`, or `_ = name;` for a
//! top-level `const name = @import("path.zig")` of the same file. The condition
//! of an `if` is not evaluated. A discard in a loop, a `switch` prong, an inner
//! block, a function, or a container wires nothing, and neither does an import
//! by module name.
//!
//! The checks' own modules under `tools/check/source_check/` run through the
//! `inline for` over `checks` in `tools/check/source_check.zig`, which this rule
//! does not read, so `test_wiring.zig` holds that subtree instead.

const std = @import("std");
const Ast = std.zig.Ast;
const source_tree = @import("source_tree.zig");
const zig_syntax = @import("zig_syntax.zig");

const trees = [_][]const u8{ "src", "test", "bindings", "cli", "tools", "apps", "bench", "examples", "interop", "conformance" };

/// `test_wiring.zig` holds the checks' own modules.
const held_elsewhere = "tools/check/source_check/";

const Sources = std.StringHashMapUnmanaged([:0]const u8);

const Collect = struct {
    arena: std.mem.Allocator,
    sources: *Sources,

    fn visit(self: Collect, path: []const u8, contents: []u8) std.mem.Allocator.Error!void {
        if (std.mem.startsWith(u8, path, held_elsewhere)) return;
        try self.sources.put(self.arena, try self.arena.dupe(u8, path), try self.arena.dupeSentinel(u8, contents, 0));
    }
};

/// Hold every first-party Zig file that declares a test to `test_roots`, the
/// root files of the build's test compilations.
pub fn holdTestReach(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    test_roots: []const []const u8,
    violations: *std.ArrayList([]const u8),
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var sources: Sources = .empty;
    for (trees) |tree| {
        try source_tree.visitSourceFiles(io, gpa, root, violations, "test reach", tree, &source_tree.isZigPath, Collect{ .arena = arena, .sources = &sources }, Collect.visit);
    }
    for (test_roots) |path| {
        if (!sources.contains(path)) try violations.append(gpa, try describeUnwalked(gpa, path));
    }

    var findings: std.ArrayList(Finding) = .empty;
    try unreached(arena, &sources, test_roots, &findings);
    for (findings.items) |finding| try violations.append(gpa, switch (finding.kind) {
        .unparsed => try gpa.print("{s}: does not parse as Zig, so the test reach check cannot read it", .{finding.path}),
        .unreached => try describe(gpa, finding.path, test_roots),
    });
}

const Finding = struct {
    path: []const u8,
    kind: enum { unreached, unparsed },
};

/// The files in `sources` that declare a test no root in `root_paths` reaches,
/// and the candidates that do not parse, sorted by path. Only roots, reached
/// files, and files with `test` at a line start are parsed.
fn unreached(
    arena: std.mem.Allocator,
    sources: *const Sources,
    root_paths: []const []const u8,
    out: *std.ArrayList(Finding),
) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    for (root_paths) |path| {
        if ((try seen.getOrPut(arena, path)).found_existing) continue;
        try queue.append(arena, path);
    }
    var wired: std.ArrayList([]const u8) = .empty;
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const path = queue.items[next];
        const source = sources.get(path) orelse continue;
        // The compiler refuses a reached file that does not parse.
        const tree = try parse(arena, source) orelse continue;
        const base = std.Io.Dir.path.dirname(path) orelse "";
        wired.clearRetainingCapacity();
        try appendWired(arena, &tree, &wired);
        for (wired.items) |target| {
            const resolved = try std.Io.Dir.path.resolve(arena, &.{ base, target });
            if (!sources.contains(resolved) or (try seen.getOrPut(arena, resolved)).found_existing) continue;
            try queue.append(arena, resolved);
        }
    }

    var it = sources.iterator();
    while (it.next()) |entry| {
        const path = entry.key_ptr.*;
        const source = entry.value_ptr.*;
        if (seen.contains(path) or !opensTestAtLineStart(source)) continue;
        const tree = try parse(arena, source) orelse {
            try out.append(arena, .{ .path = path, .kind = .unparsed });
            continue;
        };
        if (declaresTest(&tree)) try out.append(arena, .{ .path = path, .kind = .unreached });
    }
    std.mem.sort(Finding, out.items, {}, struct {
        fn less(_: void, lhs: Finding, rhs: Finding) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
}

/// The syntax tree of `source`, or null when it does not parse.
fn parse(arena: std.mem.Allocator, source: [:0]const u8) !?Ast {
    const tree = try Ast.parse(arena, source, .{ .mode = .zig });
    return if (tree.errors.len == 0) tree else null;
}

/// A cheap filter before parsing: a `test` at any depth starts a line after
/// its indentation. It may admit a file with none, never miss one with a test.
fn opensTestAtLineStart(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "test")) return true;
    }
    return false;
}

/// True when `tree` holds a `test` declaration at any depth. A top-level one
/// whose body only wires imports is not a test of its own, and a nested one
/// always is.
fn declaresTest(tree: *const Ast) bool {
    const top_level = tree.rootDecls();
    var index: u32 = 0;
    while (index < tree.nodes.len) : (index += 1) {
        const decl: Ast.Node.Index = @fromBackingInt(@intCast(index));
        if (tree.nodeTag(decl) != .test_decl) continue;
        if (std.mem.findScalar(Ast.Node.Index, top_level, decl) == null) return true;
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, tree.nodeData(decl).opt_token_and_node[1]) orelse return true;
        for (statements) |statement| if (wiredPath(tree, statement) == null) return true;
    }
    return false;
}

/// Append the `.zig` paths `tree` discards in a top-level `test` or `comptime`
/// block, directly or under an `if`.
fn appendWired(arena: std.mem.Allocator, tree: *const Ast, out: *std.ArrayList([]const u8)) !void {
    for (tree.rootDecls()) |decl| {
        const body = switch (tree.nodeTag(decl)) {
            .test_decl => tree.nodeData(decl).opt_token_and_node[1],
            .@"comptime" => tree.nodeData(decl).node,
            else => continue,
        };
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, body) orelse continue;
        for (statements) |statement| try appendStatement(arena, tree, statement, out);
    }
}

/// Append the path `statement` discards, or the paths each branch of an `if`
/// statement discards. Any other statement wires nothing.
fn appendStatement(arena: std.mem.Allocator, tree: *const Ast, statement: Ast.Node.Index, out: *std.ArrayList([]const u8)) std.mem.Allocator.Error!void {
    if (discarded(tree, statement) != null) {
        const path = wiredPath(tree, statement) orelse return;
        return out.append(arena, path);
    }
    const branch = tree.fullIf(statement) orelse return;
    try appendBranch(arena, tree, branch.ast.then_expr, out);
    if (branch.ast.else_expr.unwrap()) |otherwise| try appendBranch(arena, tree, otherwise, out);
}

/// A branch is a block of statements or one statement.
fn appendBranch(arena: std.mem.Allocator, tree: *const Ast, branch: Ast.Node.Index, out: *std.ArrayList([]const u8)) std.mem.Allocator.Error!void {
    var buffer: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, branch) orelse return appendStatement(arena, tree, branch, out);
    for (statements) |statement| try appendStatement(arena, tree, statement, out);
}

/// The `.zig` path `statement` wires, or null unless it discards an
/// `@import("….zig")` or a top-level `const` bound to one.
fn wiredPath(tree: *const Ast, statement: Ast.Node.Index) ?[]const u8 {
    const operand = discarded(tree, statement) orelse return null;
    return zig_syntax.importedFile(tree, operand) orelse importedByName(tree, operand);
}

/// The operand of the statement `_ = operand;`, or null for another statement.
fn discarded(tree: *const Ast, statement: Ast.Node.Index) ?Ast.Node.Index {
    if (tree.nodeTag(statement) != .assign) return null;
    const target, const operand = tree.nodeData(statement).node_and_node;
    if (tree.nodeTag(target) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(target)), "_")) return null;
    return operand;
}

/// The path a top-level `const` named by `operand` imports, or null.
fn importedByName(tree: *const Ast, operand: Ast.Node.Index) ?[]const u8 {
    if (tree.nodeTag(operand) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(operand));
    for (tree.rootDecls()) |decl| {
        const declaration = tree.fullVarDecl(decl) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(declaration.ast.mut_token), "const")) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(declaration.ast.mut_token + 1), name)) continue;
        return zig_syntax.importedFile(tree, declaration.ast.init_node.unwrap() orelse return null);
    }
    return null;
}

/// The violation for `path`, naming the roots that can import it. A root's
/// module holds only the files at or below the root's own directory.
fn describe(gpa: std.mem.Allocator, path: []const u8, root_paths: []const []const u8) ![]const u8 {
    var importers: std.ArrayList(u8) = .empty;
    defer importers.deinit(gpa);
    for (root_paths) |root_path| {
        const directory = std.Io.Dir.path.dirname(root_path) orelse "";
        const below = directory.len == 0 or
            (std.mem.startsWith(u8, path, directory) and path.len > directory.len and path[directory.len] == '/');
        if (!below) continue;
        if (importers.items.len != 0) try importers.appendSlice(gpa, ", ");
        try importers.appendSlice(gpa, root_path);
    }
    if (importers.items.len == 0) return gpa.print(
        "{s}: declares tests no test root can import, because a root reaches only files at or below its own directory. Register a test compilation rooted at or above it in the build.",
        .{path},
    );
    return gpa.print(
        "{s}: declares tests no test root reaches, so they never run. Discard its import in a top-level `test` or `comptime` block of {s}, or of a file one of them reaches.",
        .{ path, importers.items },
    );
}

/// The violation for a test root the walk did not collect. The build is right to
/// compile it, so the remedy is in the walk.
fn describeUnwalked(gpa: std.mem.Allocator, path: []const u8) ![]const u8 {
    return gpa.print(
        "{s}: the build compiles tests rooted at this path, but the test reach check does not walk its tree. Add the tree to `trees` in tools/check/source_check/test_reach.zig.",
        .{path},
    );
}

fn probe(arena: std.mem.Allocator, files: []const [2][]const u8, root_paths: []const []const u8) ![]const []const u8 {
    var sources: Sources = .empty;
    for (files) |file| try sources.put(arena, file[0], try arena.dupeSentinel(u8, file[1], 0));
    var findings: std.ArrayList(Finding) = .empty;
    try unreached(arena, &sources, root_paths, &findings);
    const paths = try arena.alloc([]const u8, findings.items.len);
    for (findings.items, paths) |finding, *path| {
        try std.testing.expect(finding.kind == .unreached);
        path.* = finding.path;
    }
    return paths;
}

fn expectDark(files: []const [2][]const u8, root_paths: []const []const u8, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const dark = try probe(arena_state.allocator(), files, root_paths);
    try std.testing.expectEqual(expected.len, dark.len);
    for (expected, dark) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "each wiring form in a test or comptime block reaches its file" {
    try expectDark(&.{
        .{ "t/root.zig", "const named = @import(\"named.zig\");\npub const public = @import(\"public.zig\");\ntest {\n    _ = named;\n    _ = @import(\"direct.zig\");\n}\ncomptime {\n    _ = public;\n    _ = @import(\"held.zig\");\n}\n" },
        .{ "t/named.zig", "test \"n\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "t/direct.zig", "test \"d\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "t/public.zig", "test \"p\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "t/held.zig", "test \"h\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "t/lonely.zig", "test \"l\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "t/helper.zig", "pub const x = 1;\n" },
    }, &.{"t/root.zig"}, &.{"t/lonely.zig"});
}

test "reach follows a two-level chain and a named test block" {
    try expectDark(&.{
        .{ "r/root.zig", "const mid = @import(\"sub/mid.zig\");\ncomptime {\n    _ = mid;\n}\n" },
        .{ "r/sub/mid.zig", "pub const leaf = @import(\"leaf.zig\");\ntest \"wires\" {\n    _ = leaf;\n}\n" },
        .{ "r/sub/leaf.zig", "test \"leaf\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
    }, &.{"r/root.zig"}, &.{});
    try expectDark(&.{
        .{ "r/root.zig", "const mid = @import(\"sub/mid.zig\");\ncomptime {\n    _ = mid;\n}\n" },
        .{ "r/sub/mid.zig", "pub const leaf = @import(\"leaf.zig\");\ntest \"wires\" {\n    _ = 1;\n}\n" },
        .{ "r/sub/leaf.zig", "test \"leaf\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
    }, &.{"r/root.zig"}, &.{"r/sub/leaf.zig"});
}

test "a test on the first line and a typed import are read" {
    try expectDark(&.{
        .{ "f/root.zig", "test {\n    _ = typed;\n}\nconst typed: type = @import(\"typed.zig\");\n" },
        .{ "f/typed.zig", "test \"t\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "f/first.zig", "test {\n    try @import(\"std\").testing.expect(true);\n}\n" },
    }, &.{"f/root.zig"}, &.{"f/first.zig"});
}

test "a discard under an if wires its file in either branch and at any depth" {
    const leaf = "test {\n    try @import(\"std\").testing.expect(true);\n}\n";
    try expectDark(&.{
        .{ "i/root.zig", "const other = @import(\"other.zig\");\ncomptime {\n    if (a) {\n        _ = @import(\"then.zig\");\n    } else {\n        _ = other;\n    }\n    if (a) {\n        if (b) _ = @import(\"deep.zig\") else _ = @import(\"single.zig\");\n    }\n}\n" },
        .{ "i/then.zig", leaf },
        .{ "i/other.zig", leaf },
        .{ "i/deep.zig", leaf },
        .{ "i/single.zig", leaf },
        .{ "i/dark.zig", leaf },
    }, &.{"i/root.zig"}, &.{"i/dark.zig"});
}

test "a discard in a loop, a switch prong, or an inner block wires nothing" {
    const leaf = "test {\n    try @import(\"std\").testing.expect(true);\n}\n";
    try expectDark(&.{
        .{ "l/root.zig", "const looped = @import(\"looped.zig\");\ncomptime {\n    inline for (.{1}) |_| {\n        _ = looped;\n    }\n    switch (a) {\n        else => _ = @import(\"pronged.zig\"),\n    }\n    {\n        _ = @import(\"inner.zig\");\n    }\n}\n" },
        .{ "l/looped.zig", leaf },
        .{ "l/pronged.zig", leaf },
        .{ "l/inner.zig", leaf },
    }, &.{"l/root.zig"}, &.{ "l/inner.zig", "l/looped.zig", "l/pronged.zig" });
}

test "a commented-out discard and a module import wire nothing" {
    try expectDark(&.{
        .{ "n/root.zig", "const off = @import(\"off.zig\");\nconst module = @import(\"module\");\ntest {\n    // _ = off;\n    // _ = @import(\"off.zig\");\n    _ = module;\n    _ = @import(\"module\");\n}\n" },
        .{ "n/off.zig", "test \"o\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
        .{ "n/module.zig", "test \"m\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
    }, &.{"n/root.zig"}, &.{ "n/module.zig", "n/off.zig" });
}

test "a block of import discards alone declares no test" {
    try expectDark(&.{
        .{ "w/wiring.zig", "test {\n    _ = @import(\"x.zig\");\n}\ncomptime {\n    _ = 1;\n}\n" },
        .{ "w/real.zig", "test {\n    _ = @import(\"x.zig\");\n}\ntest \"real\" {\n    try @import(\"std\").testing.expect(true);\n}\n" },
    }, &.{}, &.{"w/real.zig"});
}

test "a test that discards a call's result is a test, and an import discard is not" {
    try expectDark(&.{
        .{ "c/call.zig", "test {\n    _ = try parse(1);\n}\n" },
        .{ "c/value.zig", "const x = 1;\ntest {\n    _ = x;\n}\n" },
        .{ "c/field.zig", "test {\n    _ = @import(\"a.zig\").Sub;\n}\n" },
        .{ "c/wiring.zig", "const a = @import(\"a.zig\");\ntest {\n    _ = a;\n    _ = @import(\"b.zig\");\n}\n" },
    }, &.{}, &.{ "c/call.zig", "c/field.zig", "c/value.zig" });
}

test "a test inside a function-returned struct is held to a root" {
    const generic = "fn Tests(comptime B: type) type {\n    return struct {\n        test \"t\" {\n            try @import(\"std\").testing.expect(B == u8);\n        }\n    };\n}\n";
    try expectDark(&.{
        .{ "g/root.zig", "test {\n    _ = @import(\"reached.zig\");\n}\n" },
        .{ "g/reached.zig", generic },
        .{ "g/dark.zig", generic },
        .{ "g/wiring.zig", "const S = struct {\n    test {\n        _ = @import(\"x.zig\");\n    }\n};\n" },
    }, &.{"g/root.zig"}, &.{ "g/dark.zig", "g/wiring.zig" });
}

test "the remedy names only roots that can import the file, or none" {
    const gpa = std.testing.allocator;
    const roots = [_][]const u8{ "tools/check/source_check.zig", "tools/gen/agent_index.zig", "test/all_test.zig" };
    const nearby = try describe(gpa, "tools/check/x.zig", &roots);
    defer gpa.free(nearby);
    try std.testing.expect(std.mem.find(u8, nearby, "of tools/check/source_check.zig, or of a file") != null);
    try std.testing.expect(std.mem.find(u8, nearby, "agent_index") == null);

    const homeless = try describe(gpa, "bench/x.zig", &roots);
    defer gpa.free(homeless);
    try std.testing.expect(std.mem.find(u8, homeless, "no test root can import") != null);
    try std.testing.expect(std.mem.find(u8, homeless, ".zig,") == null);
    try std.testing.expect(std.mem.find(u8, homeless, "tools/") == null);
}

test "a root outside the walked trees blames the walk, not the build" {
    const gpa = std.testing.allocator;
    const message = try describeUnwalked(gpa, "extra/all_test.zig");
    defer gpa.free(message);
    try std.testing.expect(std.mem.startsWith(u8, message, "extra/all_test.zig: the build compiles tests rooted at this path"));
    try std.testing.expect(std.mem.find(u8, message, "does not walk its tree") != null);
    try std.testing.expect(std.mem.find(u8, message, "`trees` in tools/check/source_check/test_reach.zig") != null);
    try std.testing.expect(std.mem.find(u8, message, "not a first-party") == null);
}
