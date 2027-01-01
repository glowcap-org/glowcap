//! Test wiring the syntax rule in `test_reach.zig` does not read: every
//! TypeScript test a build step must name, and the checks' own Zig modules,
//! which run through the `inline for` over `checks` in
//! `tools/check/source_check.zig`.

const std = @import("std");
const appendViolation = @import("violation_log.zig").appendViolation;
const blankComments = @import("text_match.zig").blankComments;
const entry_wiring = @import("entry_wiring.zig");
const source_tree = @import("source_tree.zig");

pub fn check(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    try checkTypeScript(io, gpa, root, violations);
    try checkTypeChecked(io, gpa, root, violations);
    try checkCheckerTests(io, gpa, root, violations);
}

/// Every Rooms TypeScript test is either in the ordinary aggregate batches or
/// owns a named product scenario in the Rooms build package. Merely placing a
/// `Deno.test` file under the test directory does not make any build step run
/// it, so `rooms.zig` and its subject modules are the one authority this
/// inventory checks.
const TypeScriptSuite = struct {
    dir: []const u8,
    owners: []const []const u8,
    named_by: NamedBy = .file,

    /// How the owners name a test. A build file also quotes a folder it only
    /// works in, so a folder names its tests only where a step runs folders.
    const NamedBy = enum {
        /// Its path from the repository root.
        file,
        /// That path, or the one from `dir` when the step runs there.
        file_from_dir,
        /// The folder that directly holds it.
        folder,
    };
};

const typescript_suites = [_]TypeScriptSuite{
    .{ .dir = "test/driver/transports", .owners = &.{"tools/build/"} },
    .{ .dir = "apps/rooms/test", .owners = &.{ "tools/build/rooms.zig", "tools/build/rooms/" }, .named_by = .folder },
    .{ .dir = "bindings/ts", .owners = &.{"tools/build/"}, .named_by = .file_from_dir },
};

fn checkTypeScript(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    for (typescript_suites) |suite| try checkTypeScriptSuite(io, gpa, root, suite, violations);
}

fn checkTypeScriptSuite(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    suite: TypeScriptSuite,
    violations: *std.ArrayList([]const u8),
) !void {
    var owners: std.ArrayList(u8) = .empty;
    defer owners.deinit(gpa);
    for (suite.owners) |owner| {
        const body = (try source_tree.readSourceSubject(io, gpa, root, owner)) orelse {
            try appendViolation(gpa, violations, "{s}: failed to read the owner of the {s} tests", .{ owner, suite.dir });
            return;
        };
        defer gpa.free(body);
        try owners.appendSlice(gpa, body);
    }

    var test_dir = root.openDir(io, suite.dir, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to open for test wiring check with {s}", .{
            suite.dir,
            @errorName(err),
        });
        return;
    };
    defer test_dir.close(io);
    var walker = try test_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, "_test.ts")) continue;
        const rooted = try gpa.print("{s}/{s}", .{ suite.dir, entry.path });
        defer gpa.free(rooted);
        const named = switch (suite.named_by) {
            .file => quotes(owners.items, rooted),
            .file_from_dir => quotes(owners.items, rooted) or quotes(owners.items, entry.path),
            .folder => quotes(owners.items, std.Io.Dir.path.dirname(rooted).?),
        };
        if (!named) try appendViolation(
            gpa,
            violations,
            "{s}/{s}: no build step names it, so it never runs",
            .{ suite.dir, entry.path },
        );
    }
}

/// Whether `source` holds `name` as a whole string literal.
fn quotes(source: []const u8, name: []const u8) bool {
    var rest = source;
    while (std.mem.find(u8, rest, name)) |at| {
        const end = at + name.len;
        if (at > 0 and rest[at - 1] == '"' and end < rest.len and rest[end] == '"') return true;
        rest = rest[at + 1 ..];
    }
    return false;
}

/// The build file whose first `deno check` command names the type-checked
/// roots, each a directory or one file.
const type_check_owner = "tools/build/bindings_steps.zig";

/// Trees a type check reaches without a root in that command. The binding's
/// `check` task globs every module beneath it, and the site step lists each
/// example it walks.
const type_checked_whole = [_][]const u8{ "bindings/ts", "site/examples" };

/// Every TypeScript module is under a type-checked root. `deno run` and
/// `deno test --no-check` start a module without checking its types, so one
/// outside every root fails only when a run reaches the stale line.
fn checkTypeChecked(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const owner = (try source_tree.readSourceSubject(io, gpa, root, type_check_owner)) orelse {
        try appendViolation(gpa, violations, "{s}: failed to read the owner of the type-checked roots", .{type_check_owner});
        return;
    };
    defer gpa.free(owner);
    blankComments(owner);
    const roots = typeCheckRoots(owner) orelse {
        try appendViolation(gpa, violations, "{s}: no `deno check` command names the type-checked roots", .{type_check_owner});
        return;
    };

    var top = try root.openDir(io, ".", .{ .iterate = true });
    defer top.close(io);
    var entries = top.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory or !source_tree.sourceTreeDirectory(entry.name)) continue;
        const files = (try source_tree.collectSourceFiles(io, gpa, root, entry.name, source_tree.isTypeScriptPath)) orelse continue;
        defer {
            for (files) |path| gpa.free(path);
            gpa.free(files);
        }
        for (files) |path| {
            if (typeChecked(roots, path)) continue;
            try appendViolation(
                gpa,
                violations,
                "{s}: no type check reaches it, so add its directory to the `deno check` command in {s}",
                .{ path, type_check_owner },
            );
        }
    }
}

/// The arguments of the first `deno check` command in `source`, still quoted.
fn typeCheckRoots(source: []const u8) ?[]const u8 {
    const command = "\"deno\", \"check\",";
    const start = (std.mem.find(u8, source, command) orelse return null) + command.len;
    const len = std.mem.findScalar(u8, source[start..], '}') orelse return null;
    return source[start..][0..len];
}

/// True when `path` is a root in `roots`, or sits beneath one or beneath a
/// tree checked whole.
fn typeChecked(roots: []const u8, path: []const u8) bool {
    for (type_checked_whole) |tree| if (beneath(tree, path)) return true;
    var quoted = std.mem.splitScalar(u8, roots, '"');
    _ = quoted.next();
    while (quoted.next()) |name| {
        if (beneath(name, path)) return true;
        _ = quoted.next();
    }
    return false;
}

fn beneath(tree: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, tree)) return false;
    return path.len == tree.len or path[tree.len] == '/';
}

const checker_root = entry_wiring.checker_root;
const checker_modules = entry_wiring.checker_modules;

/// The checks' own unit tests reach their artifact the same way. Zig compiles
/// a file's `test` declarations only when a test block refers to the file. The
/// `test` block of `checker_root` refers to every module in its `checks` list
/// and imports the nested modules the list does not name. A check module with
/// tests that neither does has tests that pass by never running.
fn checkCheckerTests(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const root_source = root.readFileAlloc(io, checker_root, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read for checker test wiring with {s}", .{ checker_root, @errorName(err) });
        return;
    };
    defer gpa.free(root_source);
    const block = testBlock(root_source) orelse {
        try appendViolation(gpa, violations, "{s}: has no `test {{` block to import the check modules' tests", .{checker_root});
        return;
    };

    const list = entry_wiring.readChecksList(root_source) orelse {
        try appendViolation(gpa, violations, entry_wiring.no_list, .{checker_root});
        return;
    };

    var dir = root.openDir(io, checker_modules, .{ .iterate = true }) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to open for checker test wiring with {s}", .{ checker_modules, @errorName(err) });
        return;
    };
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const source = dir.readFileAlloc(io, entry.path, gpa, .limited(4 << 20)) catch |err| {
            try appendViolation(gpa, violations, "{s}/{s}: failed to read for checker test wiring with {s}", .{ checker_modules, entry.path, @errorName(err) });
            continue;
        };
        defer gpa.free(source);
        // A comment after the opening brace would hide the declaration.
        blankComments(source);
        if (!declaresTest(source)) continue;
        if (!try imports(gpa, block, entry.path) and !try entry_wiring.isListed(gpa, root_source, list, entry.path)) try appendViolation(
            gpa,
            violations,
            "{s}/{s}: declares tests the `test` block in {s} does not reach, so they never run; " ++
                "list the module in `checks` there, or add `_ = @import(\"source_check/{s}\");` to the block for a nested module",
            .{ checker_modules, entry.path, checker_root, entry.path },
        );
    }
}

/// The body of the root's anonymous `test` block, with comments blanked in
/// place, because a commented-out import runs nothing and wires nothing.
fn testBlock(source: []u8) ?[]const u8 {
    blankComments(source);
    return blockAfter(source, "\ntest {\n");
}

/// The text between a block's `open` line and its closing brace at column zero.
fn blockAfter(source: []const u8, open: []const u8) ?[]const u8 {
    const start = (std.mem.find(u8, source, open) orelse return null) + open.len;
    const len = std.mem.find(u8, source[start..], "\n}") orelse return null;
    return source[start..][0..len];
}

/// True when a line of `source` opens a `test` declaration: a named one, an
/// anonymous one, or one named for a declaration, at any indent.
fn declaresTest(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, code, "test ") and std.mem.endsWith(u8, code, "{")) return true;
    }
    return false;
}

/// True when `block` imports the module at `path` under the modules directory.
fn imports(gpa: std.mem.Allocator, block: []const u8, path: []const u8) !bool {
    const line = try gpa.print("_ = @import(\"source_check/{s}\");", .{path});
    defer gpa.free(line);
    return std.mem.find(u8, block, line) != null;
}

test "a folder names the tests directly in it, and only where a step runs folders" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "suite/ui/state");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "run(&.{\"suite/ui\"});\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "suite/ui/a_test.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "suite/ui/state/b_test.ts", .data = "" });
    for ([_]TypeScriptSuite.NamedBy{ .folder, .file, .file_from_dir }, [_]usize{ 1, 2, 2 }) |named_by, refused| {
        var violations: std.ArrayList([]const u8) = .empty;
        defer {
            for (violations.items) |violation| gpa.free(violation);
            violations.deinit(gpa);
        }
        try checkTypeScriptSuite(io, gpa, tmp.dir, .{ .dir = "suite", .owners = &.{"build.zig"}, .named_by = named_by }, &violations);
        try std.testing.expectEqual(refused, violations.items.len);
        if (named_by == .folder)
            try std.testing.expectEqualStrings("suite/ui/state/b_test.ts: no build step names it, so it never runs", violations.items[0]);
    }
}

test "a TypeScript module is type-checked only beneath a named root" {
    const roots = typeCheckRoots(
        \\    const check = add(b, &.{ "deno", "fmt", "--check" });
        \\    const types = add(b, &.{
        \\        "deno", "check", "apps", "site/brand_mark.ts", "test",
        \\    });
        \\    const later = add(b, &.{ "deno", "check", "elsewhere" });
    ).?;
    try std.testing.expect(typeChecked(roots, "apps/rooms/web/main.tsx"));
    try std.testing.expect(typeChecked(roots, "site/brand_mark.ts"));
    try std.testing.expect(typeChecked(roots, "test/interface/typescript/pair.ts"));
    try std.testing.expect(typeChecked(roots, "bindings/ts/runtime/gc.ts"));
    // A sibling whose name only starts with a root's is outside it.
    try std.testing.expect(!typeChecked(roots, "tests/pair.ts"));
    try std.testing.expect(!typeChecked(roots, "site/video/render.ts"));
    try std.testing.expect(!typeChecked(roots, "elsewhere/a.ts"));
    try std.testing.expect(typeCheckRoots("add(b, &.{ \"deno\", \"fmt\" });") == null);
}

test "a module's tests run only when the root's test block imports the module" {
    const gpa = std.testing.allocator;
    const root_source = try gpa.dupe(u8,
        \\const a = @import("source_check/a.zig");
        \\
        \\test {
        \\    _ = @import("source_check/b/c.zig");
        \\    // _ = @import("source_check/d.zig");
        \\}
        \\
        \\test "named" {}
    );
    defer gpa.free(root_source);
    const block = testBlock(root_source).?;
    try std.testing.expect(!try imports(gpa, block, "d.zig"));
    try std.testing.expect(try imports(gpa, block, "b/c.zig"));
    // A module the root imports for its code alone has unwired tests.
    try std.testing.expect(!try imports(gpa, block, "a.zig"));
    try std.testing.expect(!try imports(gpa, block, "c.zig"));
    var no_block = "test \"named\" {}\n".*;
    try std.testing.expect(testBlock(&no_block) == null);

    try std.testing.expect(declaresTest("const x = 1;\ntest \"x is one\" {\n}\n"));
    try std.testing.expect(declaresTest("test {\n    _ = x;\n}\n"));
    try std.testing.expect(declaresTest("const T = struct {\n    test parse {\n    }\n};\n"));
    try std.testing.expect(!declaresTest("// test \"commented\"\nconst s = \"test \\\"quoted\\\"\";\n"));
    var trailing = "test \"x is one\" { // why\n}\n".*;
    try std.testing.expect(!declaresTest(&trailing));
    blankComments(&trailing);
    try std.testing.expect(declaresTest(&trailing));
}
