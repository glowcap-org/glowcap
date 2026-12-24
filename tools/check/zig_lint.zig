//! Run Zig source diagnostics and check file reachability and private names
//! in the same parse. An import counts even in a conditional branch.
const std = @import("std");
const Ast = std.zig.Ast;
const source_tree = @import("source_check/source_tree.zig");
const appendViolation = @import("source_check/violation_log.zig").appendViolation;

// Quoted identifiers and literal @field lookups share the same spelling.
fn identifier(token: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, token, "@\"")) token[2 .. token.len - 1] else token;
}

const File = struct {
    imports: std.ArrayList([]const u8) = .empty,
    reached: bool = false,
};

const Lint = struct {
    gpa: std.mem.Allocator,
    findings: std.ArrayList([]const u8) = .empty,
    arena: std.heap.ArenaAllocator,
    files: std.array_hash_map.String(File) = .empty,

    fn init(gpa: std.mem.Allocator) Lint {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    fn reach(self: *Lint, roots: []const []const u8) !void {
        const arena = self.arena.allocator();
        var pending: std.ArrayList([]const u8) = .empty;
        for (roots) |path| {
            if (!self.files.contains(path)) {
                try appendViolation(self.gpa, &self.findings, "{s}: build entry point missing from Zig sources", .{path});
                continue;
            }
            try pending.append(arena, path);
        }
        while (pending.pop()) |path| {
            const entry = self.files.getPtr(path) orelse continue;
            if (entry.reached) continue;
            entry.reached = true;
            try pending.appendSlice(arena, entry.imports.items);
        }
        for (self.files.keys(), self.files.values()) |path, entry| {
            if (!entry.reached) try appendViolation(self.gpa, &self.findings, "{s}: no import path from a build entry point", .{path});
        }
    }

    fn deinit(self: *Lint) void {
        self.arena.deinit();
        for (self.findings.items) |msg| self.gpa.free(msg);
        self.findings.deinit(self.gpa);
    }

    fn visit(self: *Lint, io: std.Io, path: []const u8) !void {
        const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, self.gpa, .limited(source_tree.source_read_limit), .of(u8), 0) catch |err| {
            return appendViolation(self.gpa, &self.findings, "{s}: cannot read Zig source ({s})", .{ path, @errorName(err) });
        };
        defer self.gpa.free(source);
        try self.file(path, source);
    }

    fn file(self: *Lint, path: []const u8, source: [:0]const u8) !void {
        var tree = try Ast.parse(self.gpa, source, .{ .mode = .zig });
        defer tree.deinit(self.gpa);
        // The same lowering pass as zig ast-check, including diagnostics
        // inside unused functions. Release its IR before indexing names.
        {
            var zir = try std.zig.AstGen.generate(self.gpa, tree);
            defer zir.deinit(self.gpa);
            if (zir.hasCompileErrors()) {
                var errors: std.zig.ErrorBundle.Wip = try .init(self.gpa);
                defer errors.deinit();
                try errors.addZirErrorMessages(zir, tree, source, path);
                var messages = try errors.toOwnedBundle("");
                defer messages.deinit(self.gpa);
                var output: std.Io.Writer.Allocating = .init(self.gpa);
                defer output.deinit();
                try messages.renderToWriter(.{}, &output.writer);
                return appendViolation(self.gpa, &self.findings, "{s}", .{std.mem.trimEnd(u8, output.written(), "\n")});
            }
        }

        var uses: std.StringHashMap(u2) = .init(self.gpa);
        defer uses.deinit();
        for (0..tree.tokens.len) |i| {
            const token: Ast.TokenIndex = @intCast(i);
            if (tree.tokenTag(token) != .identifier) continue;
            const slot = try uses.getOrPut(identifier(tree.tokenSlice(token)));
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* +|= 1;
        }

        const arena = self.arena.allocator();
        const entry = try self.files.getOrPutValue(arena, try arena.dupe(u8, path), .{});
        const base = std.Io.Dir.path.dirname(path) orelse ".";
        // A literal field lookup names a declaration without an identifier.
        // Ordinary strings, including import paths, never count as uses.
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            var buf: [2]Ast.Node.Index = undefined;
            const args = tree.builtinCallParams(&buf, node) orelse continue;
            if (args.len == 1) {
                const target = @import("source_check/zig_syntax.zig").importedFile(&tree, node) orelse continue;
                try entry.value_ptr.imports.append(arena, try std.Io.Dir.path.resolve(arena, &.{ base, target }));
                continue;
            }
            if (args.len != 2 or tree.nodeTag(args[1]) != .string_literal) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@field")) continue;
            const literal = tree.tokenSlice(tree.nodeMainToken(args[1]));
            if (uses.getPtr(literal[1 .. literal.len - 1])) |count| count.* = 2;
        }
        for (tree.rootDecls()) |node| {
            const decl = tree.fullVarDecl(node) orelse continue;
            if (decl.visib_token != null or decl.extern_export_token != null) continue;
            try self.checkName(path, &tree, &uses, decl.ast.mut_token + 1, tree.tokenSlice(decl.ast.mut_token));
        }
        // Include methods, even those in a type returned by a generic function.
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .fn_decl) continue;
            var buf: [1]Ast.Node.Index = undefined;
            const decl = tree.fullFnProto(&buf, node).?;
            if (decl.visib_token != null) continue;
            if (decl.extern_export_inline_token) |tok| if (tree.tokenTag(tok) == .keyword_export) continue;
            try self.checkName(path, &tree, &uses, decl.name_token orelse continue, "fn");
        }
    }

    fn checkName(self: *Lint, path: []const u8, tree: *const Ast, uses: *const std.StringHashMap(u2), token: Ast.TokenIndex, kind: []const u8) !void {
        const name = tree.tokenSlice(token);
        if (std.mem.eql(u8, name, "_") or uses.get(identifier(name)) != 1) return;
        try appendViolation(self.gpa, &self.findings, "{s}:{d}: unused private {s} `{s}`", .{ path, tree.tokenLocation(0, token).line + 1, kind, name });
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const root = std.Io.Dir.cwd();
    var lint = Lint.init(gpa);
    defer lint.deinit();
    const paths = @import("source_check/project_shape/registries.zig").zig_paths;
    for (paths) |path| {
        if (std.mem.endsWith(u8, path, ".zon")) continue;
        if (source_tree.isZigPath(path)) {
            try lint.visit(io, path);
            continue;
        }
        const files = try source_tree.collectSourceFiles(io, gpa, root, path, source_tree.isZigPath) orelse {
            try appendViolation(gpa, &lint.findings, "{s}: missing Zig source tree", .{path});
            continue;
        };
        defer {
            for (files) |file| gpa.free(file);
            gpa.free(files);
        }
        for (files) |file| try lint.visit(io, file);
    }
    if (lint.findings.items.len == 0) {
        const args = init.minimal.args.vector[1..];
        const roots = try init.arena.allocator().alloc([]const u8, args.len);
        for (args, roots) |arg, *path| path.* = std.mem.span(arg);
        try lint.reach(roots);
    }
    for (lint.findings.items) |msg| std.debug.print("{s}\n", .{msg});
    if (lint.findings.items.len != 0) std.process.exit(1);
}

test "comments, import paths and string literals cannot keep a declaration alive" {
    const gpa = std.testing.allocator;
    var lint = Lint.init(gpa);
    defer lint.deinit();
    try lint.file("fixture.zig",
        \\const model = @import("model"); // model
        \\pub const Scope = struct {
        \\    noinline fn dead() void {}
        \\};
        \\pub const description = "dead";
        \\export fn entry() void {}
        \\inline fn callback() void {}
        \\pub const handler = callback;
        \\fn reflected() void {}
        \\pub const lookup = @field(@This(), "reflected");
        \\const @"with space" = 1;
        \\pub const alias = @field(@This(), "with space");
    );
    try std.testing.expectEqual(2, lint.findings.items.len);
    try std.testing.expectEqualStrings("fixture.zig:1: unused private const `model`", lint.findings.items[0]);
    try std.testing.expectEqualStrings("fixture.zig:3: unused private fn `dead`", lint.findings.items[1]);
}

test "lint reports compiler diagnostics in uncalled functions with source locations" {
    const gpa = std.testing.allocator;
    var lint = Lint.init(gpa);
    defer lint.deinit();
    const cases = [_][2][]const u8{
        .{ "fn idle(x: u8) void {}", "unused function parameter" },
        .{ "fn idle() void { const x = 1; }", "unused local constant" },
        .{ "fn idle() u8 { var x: u8 = 1; return x; }", "never mutated" },
        .{ "const x = 1; fn idle(x: u8) u8 { return x; }", "shadows declaration" },
        .{ "fn idle(x: u8) u8 { _ = x; return x; }", "pointless discard" },
        .{ "fn idle(", "expected" },
    };
    for (cases, 0..) |case, index| {
        const source = try gpa.dupeSentinel(u8, case[0], 0);
        defer gpa.free(source);
        try lint.file("fixture.zig", source);
        try std.testing.expectEqual(index + 1, lint.findings.items.len);
        try std.testing.expect(std.mem.startsWith(u8, lint.findings.items[index], "fixture.zig:1:"));
        try std.testing.expect(std.mem.find(u8, lint.findings.items[index], case[1]) != null);
    }
}

test "file reach follows relative imports and rejects disconnected cycles" {
    var lint = Lint.init(std.testing.allocator);
    defer lint.deinit();
    try lint.file("main.zig",
        \\pub const live = @import("sub/live.zig");
        \\// @import("a.zig")
    );
    try lint.file("sub/live.zig",
        \\pub const back = @import("../main.zig");
        \\pub const leaf = @import("../leaf.zig");
    );
    try lint.file("leaf.zig", "");
    try lint.file("a.zig", "pub const b = @import(\"b.zig\");");
    try lint.file("b.zig", "pub const a = @import(\"a.zig\");");
    try lint.reach(&.{"main.zig"});
    try std.testing.expectEqual(2, lint.findings.items.len);
    try std.testing.expect(std.mem.startsWith(u8, lint.findings.items[0], "a.zig:"));
    try std.testing.expect(std.mem.startsWith(u8, lint.findings.items[1], "b.zig:"));
}
