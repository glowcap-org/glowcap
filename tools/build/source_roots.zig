//! Collect entry points once, after registration and before compile-only rewiring.
const std = @import("std");
const Step = std.Build.Step;

pub fn pass(b: *std.Build, checks: *Step.Run, lint: *Step.Run) void {
    const gpa = b.allocator;
    var seen: std.AutoHashMapUnmanaged(*Step, void) = .empty;
    var pending: std.ArrayList(*Step) = .empty;
    for (b.top_level_steps.values()) |top| pending.append(gpa, &top.step) catch @panic("OOM");

    var tests: Roots = .empty;
    var sources: Roots = .empty;
    while (pending.pop()) |step| {
        if ((seen.getOrPut(gpa, step) catch @panic("OOM")).found_existing) continue;
        pending.appendSlice(gpa, step.dependencies.items) catch @panic("OOM");
        const compile = step.cast(Step.Compile) orelse continue;
        for (compile.root_module.getGraph().modules) |module| {
            // Zig adds link dependencies later, when it serializes the build.
            for (module.link_objects.items) |object| switch (object) {
                .other_step => |other| pending.append(gpa, &other.step) catch @panic("OOM"),
                .c_source_file => |c| if (c.file == .generated) {
                    pending.append(gpa, b.graph.generated_files.items[@backingInt(c.file.generated.index)]) catch @panic("OOM");
                },
                else => {},
            };
            const source = module.root_source_file orelse continue;
            if (source != .src_path or source.src_path.owner != b) continue;
            const path = source.src_path.sub_path;
            // Named modules also supply data files to @embedFile.
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            sources.put(gpa, path, {}) catch @panic("OOM");
            if (compile.kind == .@"test" and module == compile.root_module)
                tests.put(gpa, path, {}) catch @panic("OOM");
        }
    }
    for (tests.keys()) |path| checks.addArgs(&.{ "--test-root", path });
    // Build scripts and the separately compiled package consumer run outside
    // the main package's compile steps.
    lint.addArgs(&.{
        "build.zig",
        "site/build.zig",
        "tools/check/site_output_owner.zig",
        "tools/consumer/build.zig",
        "tools/consumer/main.zig",
    });
    lint.addArgs(sources.keys());
}

const Roots = std.array_hash_map.String(void);
