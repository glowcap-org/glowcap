//! Which folders of the Rooms page may import which.
//!
//! `layers` lists them from the top. A file imports from its own folder or a
//! lower layer, so a reader follows the page downward from `main.tsx` and never
//! meets a part that reaches back up into what assembles it. Two screens on one
//! layer know nothing of each other, so either can be read alone.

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
    /// Whether the folders of this layer may import each other.
    together: bool = false,
};

const layers = [_]Layer{
    .{ .names = &.{"main.tsx"}, .is = "starts the page" },
    .{ .names = &.{"app"}, .is = "assembles the page" },
    .{ .names = &.{"help"}, .is = "explains the page" },
    .{ .names = &.{ "sidebar", "chat", "operations", "settings", "gallery" }, .is = "is a screen" },
    .{ .names = &.{ "setup", "cards", "live" }, .is = "is shown inside a screen" },
    .{ .names = &.{ "message", "rooms" }, .is = "is drawn by several screens" },
    .{ .names = &.{ "controls", "behavior" }, .is = "is shared by every screen", .together = true },
    .{ .names = &.{"session"}, .is = "talks to the open session" },
    .{ .names = &.{"content"}, .is = "reads what a message holds" },
    .{ .names = &.{"state"}, .is = "holds what the page knows" },
    .{ .names = &.{ "rust", "server", "browser" }, .is = "knows nothing of the page", .together = true },
};

/// The layer `name` stands on, or null for a name the table does not list.
fn layerOf(name: []const u8) ?usize {
    for (layers, 0..) |layer, i| {
        for (layer.names) |listed| if (std.mem.eql(u8, listed, name)) return i;
    }
    return null;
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
    const own = topName(path) orelse return;
    const from = layerOf(own) orelse return appendViolation(
        scan.gpa,
        scan.violations,
        "{s}: `{s}` has no layer, so give it one in tools/check/source_check/rooms_folders.zig or move the file into a folder that has",
        .{ path, own },
    );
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
            const to = layerOf(name) orelse continue;
            if (to > from or std.mem.eql(u8, name, own) or (to == from and layers[to].together)) continue;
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
    for ([_][]const u8{ "app/start", "behavior", "browser", "cards", "chat", "content", "controls", "gallery", "help", "live", "message", "notes", "operations", "rooms", "rust", "server", "session", "settings", "setup", "sidebar", "state" }) |dir| {
        var buffer: [64]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.mem.print(&buffer, ui_dir ++ "/{s}", .{dir}));
    }
    for ([_][2][]const u8{
        .{ "main.tsx", "import { a } from \"./app/a.ts\";\nimport { b } from \"./browser/b.ts\";\n" },
        .{ "app/start/session.ts", "import { a } from \"../a.ts\";\nimport { c } from \"../../cards/c.ts\";\n" },
        .{ "cards/c.ts", "import { b } from \"../browser/b.ts\";\nconst late = () => import(\"../app/a.ts\");\n" },
        .{ "controls/k.ts", "import { m } from \"../behavior/m.ts\";\nimport { c } from \"../cards/c.ts\";\n" },
        .{ "chat/l.ts", "import { c } from \"../cards/c.ts\";\nimport { r } from \"../sidebar/r.ts\";\n" },
        .{ "notes/n.ts", "export const n = 1;\n" },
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
    try std.testing.expectEqual(7, violations.items.len);
    var found: [7]bool = @splat(false);
    for (violations.items) |violation| {
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/cards/c.ts imports `../app/a.ts`")) found[0] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/browser/b.ts imports `../cards/c.ts`")) found[1] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/browser/b.ts imports `../main.tsx`")) found[2] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/state/s.ts imports `../session/t.ts`")) found[3] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/controls/k.ts imports `../cards/c.ts`")) found[4] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/chat/l.ts imports `../sidebar/r.ts`")) found[5] = true;
        if (std.mem.startsWith(u8, violation, ui_dir ++ "/notes/n.ts: `notes` has no layer")) found[6] = true;
    }
    try std.testing.expectEqual([7]bool{ true, true, true, true, true, true, true }, found);
}
