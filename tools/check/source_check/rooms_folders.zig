//! Which folders of the Rooms page may import which.
//!
//! `layers` lists them from the top. A file imports from its own layer or a
//! lower one, so a reader follows the page downward from `main.tsx` and never
//! meets a part that reaches back up into what assembles it. Files and folders
//! the table does not name share the layer under `app`.

const std = @import("std");
const source_tree = @import("source_tree.zig");
const violation_log = @import("violation_log.zig");

const appendViolation = violation_log.appendViolation;

const ui_dir = "apps/rooms/web/ui";

const Layer = struct {
    /// The files and folders directly under `ui_dir` that stand on this layer.
    names: []const []const u8,
    /// What the layer is, for the reader of a refusal.
    is: []const u8,
};

const layers = [_]Layer{
    .{ .names = &.{"main.tsx"}, .is = "starts the page" },
    .{ .names = &.{"app"}, .is = "assembles the page" },
    .{ .names = &.{}, .is = "is a part of the page" },
    .{ .names = &.{ "controls", "behavior" }, .is = "is shared by every screen" },
    .{ .names = &.{"session"}, .is = "talks to the open session" },
    .{ .names = &.{"content"}, .is = "reads what a message holds" },
    .{ .names = &.{"state"}, .is = "holds what the page knows" },
    .{ .names = &.{ "rust", "server", "browser" }, .is = "knows nothing of the page" },
};
const between = 2;

fn layerOf(name: []const u8) usize {
    for (layers, 0..) |layer, i| {
        for (layer.names) |listed| if (std.mem.eql(u8, listed, name)) return i;
    }
    return between;
}

/// The file or folder directly under `ui_dir` that `path` is or belongs to, or
/// null for a path outside it.
fn topName(path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, ui_dir ++ "/")) return null;
    var names = std.mem.splitScalar(u8, path[ui_dir.len + 1 ..], '/');
    return names.first();
}

const Scan = struct { gpa: std.mem.Allocator, violations: *std.ArrayList([]const u8) };

fn visit(scan: Scan, path: []const u8, contents: []u8) std.mem.Allocator.Error!void {
    const from = layerOf(topName(path) orelse return);
    for ([_][]const u8{ "from \"", "import \"", "import(\"" }) |opening| {
        var rest: []const u8 = contents;
        while (std.mem.find(u8, rest, opening)) |at| {
            rest = rest[at + opening.len ..];
            const end = std.mem.findScalar(u8, rest, '"') orelse break;
            const specifier = rest[0..end];
            if (!std.mem.startsWith(u8, specifier, ".")) continue;
            const target = try std.Io.Dir.path.resolvePosix(scan.gpa, &.{ std.Io.Dir.path.dirnamePosix(path).?, specifier });
            defer scan.gpa.free(target);
            const name = topName(target) orelse continue;
            const to = layerOf(name);
            if (to >= from) continue;
            try appendViolation(
                scan.gpa,
                scan.violations,
                "{s} imports `{s}`: this file {s} and `{s}` {s}, so move what this file needs out of `{s}`",
                .{ path, specifier, layers[from].is, name, layers[to].is, name },
            );
        }
    }
}

pub fn checkRoomsFolders(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: std.Io.Dir,
    violations: *std.ArrayList([]const u8),
) !void {
    // A folder that moved would leave its row holding nothing.
    for (layers) |layer| for (layer.names) |name| {
        const path = try gpa.print(ui_dir ++ "/{s}", .{name});
        defer gpa.free(path);
        root.access(io, path, .{}) catch |err|
            try appendViolation(gpa, violations, "{s}: the Rooms folder order lists it and it cannot be found ({s})", .{ path, @errorName(err) });
    };
    const scan: Scan = .{ .gpa = gpa, .violations = violations };
    try source_tree.visitSourceFiles(io, gpa, root, violations, "Rooms folder order", ui_dir, source_tree.isTypeScriptPath, scan, visit);
}

test "a Rooms page file imports from its own layer or a lower one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "app/start", "behavior", "browser", "cards", "content", "controls", "rust", "server", "session", "state" }) |dir| {
        var buffer: [64]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.mem.print(&buffer, ui_dir ++ "/{s}", .{dir}));
    }
    for ([_][2][]const u8{
        .{ "main.tsx", "import { a } from \"./app/a.ts\";\nimport { b } from \"./browser/b.ts\";\n" },
        .{ "app/start/session.ts", "import { a } from \"../a.ts\";\nimport { c } from \"../../cards/c.ts\";\n" },
        .{ "cards/c.ts", "import { b } from \"../browser/b.ts\";\nconst late = () => import(\"../app/a.ts\");\n" },
        .{ "controls/k.ts", "import { m } from \"../behavior/m.ts\";\nimport { c } from \"../cards/c.ts\";\n" },
        .{ "state/s.ts", "import { b } from \"../browser/b.ts\";\nimport { t } from \"../session/t.ts\";\n" },
        .{ "browser/b.ts", "import { t } from \"../../../lib/t.ts\";\nexport {\n\tc,\n} from \"../cards/c.ts\";\nimport \"react\";\nimport \"../main.tsx\";\n" },
    }) |file| {
        var buffer: [96]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&buffer, ui_dir ++ "/{s}", .{file[0]}), .data = file[1] });
    }
    var violations: std.ArrayList([]const u8) = .empty;
    defer {
        for (violations.items) |violation| gpa.free(violation);
        violations.deinit(gpa);
    }
    try checkRoomsFolders(io, gpa, tmp.dir, &violations);
    try std.testing.expectEqual(5, violations.items.len);
    var found: [5]bool = @splat(false);
    for (violations.items) |violation| {
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/cards/c.ts imports `../app/a.ts`")) found[0] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/browser/b.ts imports `../cards/c.ts`")) found[1] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/browser/b.ts imports `../main.tsx`")) found[2] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/state/s.ts imports `../session/t.ts`")) found[3] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/controls/k.ts imports `../cards/c.ts`")) found[4] = true;
    }
    try std.testing.expectEqual([5]bool{ true, true, true, true, true }, found);
}
