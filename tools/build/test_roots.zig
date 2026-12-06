//! The root files of the test compilations the build registers, read from the
//! configured graph so the source gate holds inline tests to what the build
//! actually compiles.

const std = @import("std");
const Step = std.Build.Step;

/// Append one `--test-root <path>` to `run` per root `collect` finds.
pub fn pass(b: *std.Build, run: *Step.Run) void {
    for (collect(b)) |path| run.addArgs(&.{ "--test-root", path });
}

/// The root source file of every test compilation a top-level step reaches,
/// relative to the build root, sorted and without duplicates. A compilation
/// rooted in a generated file or in another package names no source here.
fn collect(b: *std.Build) []const []const u8 {
    const gpa = b.allocator;
    var seen: std.AutoHashMapUnmanaged(*Step, void) = .empty;
    var pending: std.ArrayList(*Step) = .empty;
    for (b.top_level_steps.values()) |top| pending.append(gpa, &top.step) catch @panic("OOM");
    var roots: std.ArrayList([]const u8) = .empty;
    while (pending.pop()) |step| {
        if ((seen.getOrPut(gpa, step) catch @panic("OOM")).found_existing) continue;
        pending.appendSlice(gpa, step.dependencies.items) catch @panic("OOM");
        const compile = step.cast(Step.Compile) orelse continue;
        if (compile.kind != .@"test") continue;
        const source = compile.root_module.root_source_file orelse continue;
        if (source != .src_path or source.src_path.owner != b) continue;
        roots.append(gpa, source.src_path.sub_path) catch @panic("OOM");
    }
    std.mem.sort([]const u8, roots.items, {}, lessThan);
    var unique: usize = 0;
    for (roots.items) |path| {
        if (unique != 0 and std.mem.eql(u8, roots.items[unique - 1], path)) continue;
        roots.items[unique] = path;
        unique += 1;
    }
    return roots.items[0..unique];
}

fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}
