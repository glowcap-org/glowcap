//! Build-process execution posture and deadline ownership.
//!
//! `tools/build/execution.zig` is the sole process-construction authority.
//! Every build-facing run names its posture at the call site (or in the typed
//! table row the call consumes). The sibling Zig-test owner additionally pins
//! declaration-to-classification completeness for the standard gate suites.

const std = @import("std");
const source_tree = @import("../source_tree.zig");
const text_match = @import("../text_match.zig");
const violation_log = @import("../violation_log.zig");
const syntax = @import("execution_deadlines/syntax.zig");
const zig_tests = @import("execution_deadlines/zig_tests.zig");

const appendViolation = violation_log.appendViolation;
const gates_path = "tools/build/gates.zig";

pub fn check(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const gates_source = root.readFileAlloc(io, gates_path, gpa, .limited(1 << 20)) catch |err| {
        try appendViolation(gpa, violations, "{s}: failed to read the Zig test deadline inventory with {s}", .{ gates_path, @errorName(err) });
        return;
    };
    defer gpa.free(gates_source);
    try zig_tests.checkSource(gpa, violations, gates_source);

    const root_source = root.readFileAlloc(io, "build.zig", gpa, .limited(1 << 21)) catch |err| {
        try appendViolation(gpa, violations, "build.zig: failed to read execution postures with {s}", .{@errorName(err)});
        return;
    };
    defer gpa.free(root_source);
    try checkBuildFile(gpa, violations, "build.zig", root_source);

    try checkBuildTree(io, gpa, root, violations);
}

fn keepZigSource(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig");
}

/// Every Zig file beneath `tools/build`, subdirectories included: the build
/// graph's subject folders construct processes the same way the top level does.
fn checkBuildTree(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    const files = (try source_tree.collectSourceFiles(io, gpa, root, "tools/build", keepZigSource)) orelse {
        try appendViolation(gpa, violations, "tools/build: failed to inventory execution postures: not a directory", .{});
        return;
    };
    defer {
        for (files) |path| gpa.free(path);
        gpa.free(files);
    }
    for (files) |path| {
        const source = root.readFileAlloc(io, path, gpa, .limited(1 << 21)) catch |err| {
            try appendViolation(gpa, violations, "{s}: failed to read execution postures with {s}", .{ path, @errorName(err) });
            continue;
        };
        defer gpa.free(source);
        try checkBuildFile(gpa, violations, path, source);
    }
}

const process_calls = [_]struct {
    marker: []const u8,
    posture_arg: usize,
    zig_test: bool = false,
    /// The argument holding a compiled artifact, which may not be a Zig test.
    artifact_arg: ?usize = null,
}{
    .{ .marker = "execution.addZigTest(", .posture_arg = 2, .zig_test = true },
    .{ .marker = "execution.addArtifact(", .posture_arg = 1, .artifact_arg = 2 },
    .{ .marker = "execution.addLiveRun(", .posture_arg = 1, .artifact_arg = 2 },
    .{ .marker = "execution.addSystemCommand(", .posture_arg = 1 },
    .{ .marker = "commands.addRootedSystemCommand(", .posture_arg = 1 },
    .{ .marker = "commands.addInstalledSystemRun(", .posture_arg = 1 },
    .{ .marker = "commands.addSystemCommandIn(", .posture_arg = 1 },
    .{ .marker = "addRootedSystemCommand(", .posture_arg = 1 },
    .{ .marker = "addSystemCommandIn(", .posture_arg = 1 },
    .{ .marker = "addInstalledSystemRun(", .posture_arg = 1 },
};

fn checkBuildFile(
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
    source: []const u8,
) !void {
    const code = try syntax.codeOnly(gpa, source);
    defer gpa.free(code);
    const execution_owner = std.mem.eql(u8, path, "tools/build/execution.zig");
    if (!execution_owner) {
        for ([_][]const u8{ ".addRunArtifact(", ".addSystemCommand(" }) |raw| {
            var raw_cursor: usize = 0;
            while (std.mem.findPos(u8, code, raw_cursor, raw)) |at| {
                raw_cursor = at + raw.len;
                const receiver = precedingIdentifier(code, at);
                if (std.mem.eql(u8, receiver, "execution")) continue;
                try appendViolation(gpa, violations, "{s}: raw `{s}{s}` bypasses tools/build/execution.zig; every build process needs an explicit execution posture", .{ path, receiver, raw[0 .. raw.len - 1] });
            }
        }
    }
    if (execution_owner) return;

    var test_names: std.ArrayList([]const u8) = .empty;
    defer test_names.deinit(gpa);
    var test_cursor: usize = 0;
    while (std.mem.findPos(u8, code, test_cursor, "b.addTest")) |call_at| {
        test_cursor = call_at + "b.addTest".len;
        if (syntax.assignedConstName(code, call_at)) |name| try test_names.append(gpa, name);
    }

    for (process_calls) |spec| {
        var cursor: usize = 0;
        while (std.mem.findPos(u8, code, cursor, spec.marker)) |call_at| {
            cursor = call_at + spec.marker.len;
            if (isFunctionDeclaration(code, call_at)) continue;
            // Qualified markers are substrings of their unqualified form.
            if (std.mem.findScalar(u8, spec.marker, '.') == null and call_at > 0 and code[call_at - 1] == '.') continue;
            const open = call_at + spec.marker.len - 1;
            const close = syntax.matchingDelimiter(code, open, '(', ')') orelse {
                try appendViolation(gpa, violations, "{s}: unterminated `{s}` execution call", .{ path, spec.marker[0 .. spec.marker.len - 1] });
                break;
            };
            const posture = syntax.nthTopLevelArg(code[open + 1 .. close], spec.posture_arg) orelse {
                try appendViolation(gpa, violations, "{s}: `{s}` is missing its explicit execution posture", .{ path, spec.marker[0 .. spec.marker.len - 1] });
                continue;
            };
            try validateExecutionPosture(gpa, violations, path, posture, spec.zig_test);
            if (spec.artifact_arg) |artifact_arg| {
                const artifact = syntax.nthTopLevelArg(code[open + 1 .. close], artifact_arg) orelse continue;
                const trimmed = std.mem.trim(u8, artifact, " \t\r\n");
                if (std.mem.find(u8, trimmed, "b.addTest") != null or text_match.inSet(test_names.items, trimmed)) {
                    try appendViolation(gpa, violations, "{s}: Zig test artifact `{s}` must run through `execution.addZigTest`, preserving standard-runner filters, leak reporting, and subprocess deadlines", .{ path, trimmed });
                }
            }
        }
    }
}

fn precedingIdentifier(code: []const u8, dot_at: usize) []const u8 {
    var start = dot_at;
    while (start > 0 and (std.ascii.isAlphanumeric(code[start - 1]) or code[start - 1] == '_')) start -= 1;
    return code[start..dot_at];
}

fn isFunctionDeclaration(code: []const u8, call_at: usize) bool {
    const start = if (std.mem.findScalarLast(u8, code[0..call_at], '\n')) |newline| newline + 1 else 0;
    var line = std.mem.trimStart(u8, code[start..call_at], " \t");
    inline for (.{ "pub ", "inline " }) |prefix| line = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
    return std.mem.startsWith(u8, line, "fn ");
}

/// `row.field`: one identifier read from another. A table row states its own
/// deadline, and `tools/build/execution.zig` refuses a value outside the
/// posture's bound while the graph is configured, so the value is bounded
/// without being a literal at the call. Any expression, call, or longer path
/// is not this shape.
fn isRowFieldRead(text: []const u8) bool {
    const owner = syntax.leadingIdentifier(text) orelse return false;
    if (owner.len + 1 >= text.len or text[owner.len] != '.') return false;
    const field = text[owner.len + 1 ..];
    const name = syntax.leadingIdentifier(field) orelse return false;
    return name.len == field.len;
}

fn validateExecutionPosture(
    gpa: std.mem.Allocator,
    violations: *std.ArrayList([]const u8),
    path: []const u8,
    text: []const u8,
    zig_test: bool,
) !void {
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(gpa);
    for (text) |byte| if (!std.ascii.isWhitespace(byte)) try compact.append(gpa, byte);
    const value = compact.items;
    if (zig_test and std.mem.eql(u8, value, ".unit_test")) return;
    const prefix = ".{.deterministic=";
    if (std.mem.startsWith(u8, value, prefix) and std.mem.endsWith(u8, value, "}")) {
        if (zig_test) {
            try appendViolation(gpa, violations, "{s}: Zig test posture must be `.unit_test`; process deadlines bound an aggregate rather than each active test", .{path});
            return;
        }
        const number = value[prefix.len .. value.len - 1];
        if (isRowFieldRead(number)) return;
        const seconds = std.fmt.parseInt(u16, number, 10) catch {
            try appendViolation(gpa, violations, "{s}: deterministic execution deadline must be a literal integer from 1 through 30, or one field a row declares (`row.deadline`)", .{path});
            return;
        };
        if (seconds == 0 or seconds > 30) {
            try appendViolation(gpa, violations, "{s}: deterministic execution deadline is {d}s; test/proof subprocesses must be 1..30s", .{ path, seconds });
        }
        return;
    }
    const memcheck_prefix = ".{.memcheck=";
    if (std.mem.startsWith(u8, value, memcheck_prefix) and std.mem.endsWith(u8, value, "}")) {
        if (!zig_test) {
            try appendViolation(gpa, violations, "{s}: `.memcheck` runs a Zig test artifact under valgrind; a process or ordinary artifact cannot use it", .{path});
            return;
        }
        const number = value[memcheck_prefix.len .. value.len - 1];
        const seconds = std.fmt.parseInt(u16, number, 10) catch 0;
        if (seconds <= 30 or seconds > 1800) {
            try appendViolation(gpa, violations, "{s}: memcheck deadline must be a literal integer from 31 through 1800; the checker multiplies the suite's own time", .{path});
        }
        return;
    }
    const profile_prefix = ".{.profile=";
    if (std.mem.startsWith(u8, value, profile_prefix) and std.mem.endsWith(u8, value, "}")) {
        if (zig_test) {
            try appendViolation(gpa, violations, "{s}: `.profile` runs a benchmark executable under callgrind; a Zig test cannot use it", .{path});
            return;
        }
        const number = value[profile_prefix.len .. value.len - 1];
        const seconds = std.fmt.parseInt(u16, number, 10) catch 0;
        if (seconds <= 30 or seconds > 1800) {
            try appendViolation(gpa, violations, "{s}: profile deadline must be a literal integer from 31 through 1800; callgrind multiplies the bench's own time", .{path});
        }
        return;
    }
    const browser_prefix = ".{.browser_proof=";
    if (!zig_test and std.mem.startsWith(u8, value, browser_prefix) and std.mem.endsWith(u8, value, "}")) {
        const number = value[browser_prefix.len .. value.len - 1];
        if (isRowFieldRead(number)) return;
        const seconds = std.fmt.parseInt(u16, number, 10) catch {
            try appendViolation(gpa, violations, "{s}: browser-proof execution deadline must be a literal integer from 31 through 900, or one field a row declares (`row.deadline`)", .{path});
            return;
        };
        if (seconds <= 30 or seconds > 900) {
            try appendViolation(gpa, violations, "{s}: browser-proof execution deadline is {d}s; a real-browser proof names 31..900s (its scenario's own deadline plus headroom), and one that fits 30s is simply deterministic", .{ path, seconds });
        }
        return;
    }
    if (std.mem.eql(u8, value, ".search")) return;
    if (!zig_test and (std.mem.eql(u8, value, ".benchmark") or
        std.mem.eql(u8, value, ".build_tool") or
        std.mem.eql(u8, value, ".child_bounded") or
        std.mem.eql(u8, value, ".real_internet") or
        std.mem.eql(u8, value, ".service"))) return;
    if (!zig_test) {
        for ([_][]const u8{ ".posture", ".posture()" }) |suffix| {
            if (!std.mem.endsWith(u8, value, suffix)) continue;
            const owner = value[0 .. value.len - suffix.len];
            if (syntax.leadingIdentifier(owner)) |identifier| {
                if (identifier.len == owner.len) return;
            }
        }
    }
    if (std.mem.eql(u8, path, "tools/build/commands.zig") and std.mem.eql(u8, value, "posture")) return;
    try appendViolation(gpa, violations, "{s}: unknown or invalid execution posture `{s}`; Zig tests use `.unit_test`, deterministic subprocesses use a literal 1..30s budget, and every unbounded process names its exact posture", .{ path, std.mem.trim(u8, text, " \t\r\n") });
}

fn expectBuildClean(source: []const u8) !void {
    const gpa = std.testing.allocator;
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |item| gpa.free(item);
        violations.deinit(gpa);
    }
    try checkBuildFile(gpa, &violations, "tools/build/fixture.zig", source);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

fn expectBuildViolation(source: []const u8, needle: []const u8) !void {
    const gpa = std.testing.allocator;
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |item| gpa.free(item);
        violations.deinit(gpa);
    }
    try checkBuildFile(gpa, &violations, "tools/build/fixture.zig", source);
    for (violations.items) |item| {
        if (std.mem.find(u8, item, needle) != null) return;
    }
    return error.ExpectedDeadlineViolation;
}

test "global execution census accepts explicit and typed-row postures" {
    try expectBuildClean(
        \\const test_run = execution.addZigTest(b, tests, .unit_test);
        \\const proof = execution.addArtifact(b, .{ .deterministic = 19 }, exe);
        \\const cache = execution.addSystemCommand(b, .build_tool, argv);
        \\const orchestrator = execution.addSystemCommand(b, .child_bounded, argv);
        \\const bench = execution.addArtifact(b, .benchmark, exe);
        \\const search = execution.addArtifact(b, .search, exe);
        \\const internet = execution.addSystemCommand(b, .real_internet, argv);
        \\const server = execution.addArtifact(b, .service, exe);
        \\const row_run = execution.addArtifact(b, row.posture, exe);
    );
}

test "global execution census rejects arbitrary raw process receivers" {
    try expectBuildViolation("const run = renamed_builder.addRunArtifact(exe);", "renamed_builder.addRunArtifact");
    try expectBuildViolation("const run = bb.addSystemCommand(argv);", "bb.addSystemCommand");
}

test "global deterministic deadline rejects 31 seconds" {
    try expectBuildViolation("const run = execution.addSystemCommand(b, .{ .deterministic = 31 }, argv);", "must be 1..30s");
}

test "browser-proof deadlines are bounded and cannot masquerade as short or unbounded" {
    try expectBuildClean("const run = execution.addSystemCommand(b, .{ .browser_proof = 330 }, argv);");
    try expectBuildViolation(
        "const run = execution.addSystemCommand(b, .{ .browser_proof = 30 }, argv);",
        "simply deterministic",
    );
    try expectBuildViolation(
        "const run = execution.addSystemCommand(b, .{ .browser_proof = 901 }, argv);",
        "31..900s",
    );
    try expectBuildViolation(
        "const run = execution.addZigTest(b, tests, .{ .browser_proof = 120 });",
        "unknown or invalid execution posture",
    );
}

test "profile is an artifact posture with a deadline in minutes" {
    try expectBuildClean("const run = execution.addArtifact(b, .{ .profile = 1800 }, exe);");
    try expectBuildViolation("const run = execution.addArtifact(b, .{ .profile = 30 }, exe);", "31 through 1800");
    try expectBuildViolation("const run = execution.addZigTest(b, tests, .{ .profile = 900 });", "cannot use it");
}

test "memcheck is a Zig test posture with a deadline in minutes" {
    try expectBuildClean("const run = execution.addZigTest(b, tests, .{ .memcheck = 900 });");
    try expectBuildViolation("const run = execution.addZigTest(b, tests, .{ .memcheck = 30 });", "31 through 1800");
    try expectBuildViolation("const run = execution.addSystemCommand(b, .{ .memcheck = 900 }, argv);", "cannot use it");
    try expectBuildViolation("const run = execution.addArtifact(b, .{ .memcheck = 900 }, exe);", "cannot use it");
}

test "Zig test execution cannot use a non-test escape posture" {
    try expectBuildViolation("const run = execution.addZigTest(b, tests, .build_tool);", "unknown or invalid execution posture");
    try expectBuildViolation("const run = execution.addZigTest(b, tests, .{ .deterministic = 7 });", "aggregate rather than each active test");
}

test "Zig test artifact cannot bypass the standard runner through addArtifact" {
    try expectBuildViolation(
        "const tests = b.addTest(.{}); const run = execution.addArtifact(b, .{ .deterministic = 4 }, tests);",
        "must run through `execution.addZigTest`",
    );
}

test "global execution census rejects unknown or implicit posture" {
    try expectBuildViolation("const run = execution.addArtifact(b, policy, exe);", "unknown or invalid execution posture");
    try expectBuildViolation("const run = execution.addArtifact(b);", "missing its explicit execution posture");
}

test "comments and strings cannot fabricate raw global process construction" {
    try expectBuildClean(
        \\// const raw = bb.addRunArtifact(exe);
        \\const quoted = "renamed.addSystemCommand(argv)";
        \\const run = execution.addArtifact(b, .{ .deterministic = 4 }, exe);
    );
}

test "a build subdirectory is walked and its raw process construction is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tools/build/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/build/nested/plant.zig", .data = "const run = bb.addRunArtifact(exe);\n" });
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |item| gpa.free(item);
        violations.deinit(gpa);
    }
    try checkBuildTree(io, gpa, tmp.dir, &violations);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expect(std.mem.startsWith(u8, violations.items[0], "tools/build/nested/plant.zig: raw `bb.addRunArtifact`"));
}

test "a deadline is a literal or one field a row declares, never an expression" {
    try expectBuildClean("fn f() void {\n    const run = execution.addSystemCommand(b, .{ .deterministic = probe.deadline }, argv);\n}\n");
    try expectBuildClean("const run = execution.addSystemCommand(b, .{ .browser_proof = proof.deadline }, argv);");
    try expectBuildClean("const run = execution.addSystemCommand(b, transport.posture(), argv);");
    try expectBuildViolation("const run = execution.addSystemCommand(b, .{ .deterministic = probe.deadline + 40 }, argv);", "one field a row declares");
    try expectBuildViolation("const run = execution.addSystemCommand(b, .{ .deterministic = std.math.maxInt(u8) }, argv);", "one field a row declares");
    try expectBuildViolation("const run = execution.addSystemCommand(b, .{ .browser_proof = pick(proof) }, argv);", "one field a row declares");
    try expectBuildViolation("const run = execution.addSystemCommand(b, postureFor(transport), argv);", "unknown or invalid execution posture");
    try expectBuildViolation("const run = execution.addSystemCommand(b, if (slow) .child_bounded else .{ .deterministic = 30 }, argv);", "unknown or invalid execution posture");
}

test "a call after an earlier function in the file is still read" {
    try expectBuildViolation("fn first() void {}\nconst run = execution.addSystemCommand(b, .{ .deterministic = 31 }, argv);\n", "must be 1..30s");
}

test "a live run and a command in a directory carry the same posture rules" {
    try expectBuildViolation("const run = execution.addLiveRun(b, some_runtime_value, exe);", "unknown or invalid execution posture");
    try expectBuildViolation(
        "const tests = b.addTest(.{}); const run = execution.addLiveRun(b, .{ .deterministic = 30 }, tests);",
        "must run through `execution.addZigTest`",
    );
    try expectBuildViolation("const run = commands.addSystemCommandIn(b, some_runtime_value, cwd, argv);", "unknown or invalid execution posture");
    try expectBuildClean("const run = execution.addLiveRun(b, .{ .deterministic = 30 }, exe);");
}

test "a call assigned to a name ending in fn is read" {
    try expectBuildViolation("const spawn_fn = commands.addRootedSystemCommand(b, some_runtime_value, argv);", "unknown or invalid execution posture");
    try expectBuildClean("pub inline fn wrap() void {\n    const run = commands.addRootedSystemCommand(b, .{ .deterministic = probe.deadline }, argv);\n}\n");
}
